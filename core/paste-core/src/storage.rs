use crate::{
    blob::Blobs,
    capture::{self, Prepared},
    query, *,
};
use rusqlite::{
    Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior,
    functions::FunctionFlags, named_params, params,
};
use std::{collections::HashSet, path::Path};

const DATABASE: &str = "paste.sqlite3";
const SCHEMA_VERSION: i64 = 7;

pub(crate) fn open_reader(dir: &Path) -> Result<Connection> {
    let db = Connection::open_with_flags(dir.join(DATABASE), OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    register_functions(&db)?;
    Ok(db)
}

pub(crate) fn open(dir: &Path) -> Result<Connection> {
    let mut db = Connection::open(dir.join(DATABASE))?;
    db.execute_batch("PRAGMA foreign_keys=ON;")?;
    db.set_transaction_behavior(TransactionBehavior::Immediate);
    register_functions(&db)?;
    initialize_schema(&mut db)?;
    // WAL changes the database header, so only enable it after accepting the schema.
    db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")?;
    Ok(db)
}

// Used by both the writer's FTS triggers and the reader's short-title searches.
fn register_functions(db: &Connection) -> Result<()> {
    db.create_scalar_function(
        "paste_normalize",
        1,
        FunctionFlags::SQLITE_UTF8
            | FunctionFlags::SQLITE_DETERMINISTIC
            | FunctionFlags::SQLITE_INNOCUOUS,
        |ctx| {
            Ok(ctx
                .get::<Option<String>>(0)?
                .as_deref()
                .map(capture::normalize))
        },
    )?;
    Ok(())
}

fn initialize_schema(db: &mut Connection) -> Result<()> {
    let tx = db.transaction()?;
    let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    let empty = "SELECT NOT EXISTS(SELECT 1 FROM sqlite_schema)";
    match version {
        SCHEMA_VERSION => (),
        // A zero version alone cannot distinguish a new file from unversioned data.
        0 if tx.query_row(empty, [], |r| r.get(0))? => {
            tx.execute_batch(include_str!("schema.sql"))?;
            tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
        }
        _ => return Err(PasteError::UnsupportedSchema(version)),
    }
    validate_schema(&tx)?;
    Ok(tx.commit()?)
}

fn validate_schema(tx: &Transaction<'_>) -> Result<()> {
    tx.prepare(
        "SELECT p.id,p.name,p.color,p.position,p.created_at,p.updated_at,
                pi.item_id,pi.position,pi.added_at,i.history_removed_at,i.custom_title
         FROM pinboards p JOIN pinboard_items pi ON p.id=pi.pinboard_id
         JOIN items i ON i.id=pi.item_id",
    )?;
    tx.prepare("SELECT search_text,custom_title FROM items_fts WHERE items_fts MATCH ?")?;
    tx.prepare("SELECT terms FROM image_text_fts WHERE image_text_fts MATCH ?")?;
    tx.prepare(image_text::NEXT_JOB_SQL)?;
    monitor_state(tx, now()?)?;
    // Missing triggers would silently leave stale entries in the search indexes.
    let triggers_present: bool = tx.query_row(
        "SELECT count(*)=5 FROM sqlite_schema WHERE type='trigger' AND tbl_name='items'
         AND name IN ('items_insert','items_update','items_delete','image_text_delete','image_text_purge')",
        [],
        |r| r.get(0),
    )?;
    if !triggers_present {
        return Err(PasteError::Storage("missing search triggers".into()));
    }
    Ok(())
}

pub(crate) fn settings(db: &Connection) -> Result<Settings> {
    let json: String = db.query_row("SELECT settings FROM config WHERE id=1", [], |r| r.get(0))?;
    Ok(serde_json::from_str(&json)?)
}

pub(crate) fn monitor_state(db: &Connection, now: i64) -> Result<MonitorState> {
    let (json, paused, image_text_revision, clear_generation): (String, bool, i64, i64) = db
        .query_row(
            "SELECT settings, coalesce(paused_until>?,0), image_text_revision,
                coalesce(json_extract(settings, '$.clear_generation'),0) FROM config WHERE id=1",
            [now],
            |row| row.try_into(),
        )?;
    Ok(MonitorState {
        settings: serde_json::from_str(&json)?,
        paused,
        image_text_revision,
        clear_generation,
    })
}

pub(crate) fn save_settings(tx: &Transaction<'_>, patch: SettingsPatch) -> Result<Settings> {
    let previous = settings(tx)?;
    let was_enabled = previous.image_text_search;
    let settings = patch.apply(previous);
    if was_enabled && !settings.image_text_search {
        image_text::reset_index(tx)?;
    }
    tx.execute(
        // Merge user preferences without replacing the internal generation counters.
        "UPDATE config SET settings=json_patch(settings, ?) WHERE id=1",
        [serde_json::to_string(&settings)?],
    )?;
    Ok(settings)
}

pub(crate) fn paused(db: &Connection, now: i64) -> Result<bool> {
    Ok(db.query_row(
        "SELECT coalesce(paused_until>?,0) FROM config WHERE id=1",
        [now],
        |r| r.get(0),
    )?)
}

pub(crate) struct CapturePolicy {
    pub clear_generation: i64,
    pub ignored: Option<IgnoreReason>,
    pub link_previews: bool,
}

impl CapturePolicy {
    pub(crate) fn rejection_since(&self, generation: i64) -> Option<IgnoreReason> {
        if self.clear_generation == generation {
            self.ignored
        } else {
            Some(IgnoreReason::Empty)
        }
    }
}

pub(crate) fn capture_policy(
    db: &Connection,
    snapshot: &RawClipboardSnapshot,
    now: i64,
) -> Result<CapturePolicy> {
    // One SELECT observes the policy and clear generation in the same SQLite snapshot.
    let (json, paused, clear_generation): (String, bool, i64) = db.query_row(
        "SELECT settings, coalesce(paused_until > ?, 0),
            coalesce(json_extract(settings, '$.clear_generation'), 0) FROM config WHERE id=1",
        [now],
        |row| row.try_into(),
    )?;
    let settings: Settings = serde_json::from_str(&json)?;
    Ok(CapturePolicy {
        clear_generation,
        ignored: capture::ignore(snapshot, &settings, paused),
        link_previews: settings.link_previews,
    })
}

pub(crate) fn clear(tx: &Transaction<'_>) -> Result<usize> {
    tx.execute(
        "UPDATE config SET settings=json_set(settings, '$.clear_generation',
        coalesce(json_extract(settings, '$.clear_generation'), 0) + 1) WHERE id=1",
        [],
    )?;
    collect_items(tx, None, now()?)
}

struct Previous {
    id: String,
    deleted: bool,
    image: bool,
    thumb: Option<String>,
}

fn previous(db: &Connection, hash: &blake3::Hash) -> Result<Option<Previous>> {
    let sql = "SELECT id, deleted_at IS NOT NULL, kind='image', thumb_blob_hash
               FROM items WHERE fingerprint = ?";
    Ok(db
        .query_row(sql, [hash.as_bytes()], |row| {
            let (id, deleted, image, thumb) = row.try_into()?;
            Ok(Previous {
                id,
                deleted,
                image,
                thumb,
            })
        })
        .optional()?)
}

/// Reusing an older UUID in the same millisecond must outrank newer UUIDs.
pub(crate) fn newest_time(db: &Connection, id: &str, now: i64) -> Result<i64> {
    let sql = "SELECT updated_at, id FROM items WHERE deleted_at IS NULL
               ORDER BY updated_at DESC, id DESC LIMIT 1";
    let top: Option<(i64, String)> = db.query_row(sql, [], |row| row.try_into()).optional()?;
    Ok(top.map_or(now, |(ts, top_id)| {
        now.max(ts + i64::from(id <= top_id.as_str()))
    }))
}

fn searchable(mut body: String, title: Option<&str>) -> String {
    if let Some(title) = title {
        let normalized = capture::normalize(title);
        if !normalized.is_empty() {
            body.push('\n');
            body.push_str(&normalized);
        }
    }
    body
}

impl Previous {
    fn bump(
        &self,
        tx: &Transaction<'_>,
        blobs: &Blobs,
        s: &RawClipboardSnapshot,
        now: i64,
    ) -> Result<IngestResult> {
        let stamp = newest_time(tx, &self.id, now)?;
        tx.execute(
            "UPDATE items SET updated_at=?, source_app_id=?, source_app_name=?,
             custom_title=CASE WHEN deleted_at IS NULL THEN custom_title END,
             meta_json=CASE WHEN deleted_at IS NULL THEN meta_json ELSE
                json_set(meta_json,'$.content_revision',coalesce(json_extract(meta_json,'$.content_revision'),0)+1) END,
             history_removed_at=NULL, deleted_at=NULL WHERE id=?",
            params![stamp, s.source_app_id, s.source_app_name, self.id],
        )?;
        Ok(Previous::result(
            Some(self),
            query::by_id(tx, blobs, &self.id)?,
        ))
    }

    fn result(previous: Option<&Self>, card: CardSummary) -> IngestResult {
        if previous.is_some_and(|item| !item.deleted) {
            IngestResult::Bumped(card)
        } else {
            IngestResult::Inserted(card)
        }
    }
}

pub(crate) enum CaptureData<'a> {
    ExistingThumbnail(String),
    Prepared(&'a Prepared<'a>, BlobHashes),
}

#[derive(Default)]
pub(crate) struct BlobHashes {
    pub payload: Option<String>,
    pub rich: Option<String>,
    pub thumb: Option<String>,
}

impl BlobHashes {
    pub(crate) fn publish(
        access: &crate::blob::BlobAccess<'_>,
        item: &Prepared<'_>,
    ) -> Result<Self> {
        Ok(Self {
            payload: access.put_optional(item.payload)?,
            rich: access.put_optional(item.rich)?,
            thumb: access.put_optional(item.thumb.as_deref())?,
        })
    }
}

pub(crate) fn thumbnail_hash(db: &Connection, hash: &blake3::Hash) -> Result<Option<String>> {
    Ok(db
        .query_row(
            "SELECT thumb_blob_hash FROM items WHERE fingerprint=? AND kind='image'",
            [hash.as_bytes()],
            |row| row.get(0),
        )
        .optional()?
        .flatten())
}

pub(crate) fn save(
    tx: &Transaction<'_>,
    blobs: &Blobs,
    device: &str,
    s: &RawClipboardSnapshot,
    hash: &blake3::Hash,
    data: CaptureData<'_>,
    now: i64,
) -> Result<Option<IngestResult>> {
    let old = previous(tx, hash)?;
    let (item, hashes) = match data {
        CaptureData::ExistingThumbnail(hash) => {
            let Some(prior) = old.filter(|prior| prior.thumb.as_ref() == Some(&hash)) else {
                return Ok(None);
            };
            return prior.bump(tx, blobs, s, now).map(Some);
        }
        CaptureData::Prepared(item, hashes) => (item, hashes),
    };
    if let Some(prior) = &old
        && !prior.image
    {
        return prior.bump(tx, blobs, s, now).map(Some);
    }
    let id = old
        .as_ref()
        .map_or_else(|| uuid::Uuid::now_v7().to_string(), |p| p.id.clone());
    let stamp = newest_time(tx, &id, now)?;
    item.write(tx, hashes, device, s, hash, (stamp, &id))?;
    let card = query::by_id(tx, blobs, &id)?;
    Ok(Some(Previous::result(old.as_ref(), card)))
}

impl Prepared<'_> {
    fn write(
        &self,
        tx: &Transaction<'_>,
        blobs: BlobHashes,
        device: &str,
        s: &RawClipboardSnapshot,
        hash: &blake3::Hash,
        sort_key: (i64, &str),
    ) -> Result<()> {
        let (stamp, id) = sort_key;
        let sql = "INSERT INTO items (
        id, kind, fingerprint, preview_text, search_text, meta_json, inline_text, payload_blob_hash,
        rich_payload_blob_hash, thumb_blob_hash, source_app_id, source_app_name, byte_size,
        created_at, updated_at, origin_device_id
    ) VALUES (
        :id, :kind, :hash, :preview, :search, :meta, :inline, :payload,
        :rich, :thumb, :app, :name, :bytes, :stamp, :stamp, :device
    ) ON CONFLICT(fingerprint) DO UPDATE SET
        updated_at = excluded.updated_at, source_app_id = excluded.source_app_id,
        source_app_name = excluded.source_app_name,
        thumb_blob_hash = excluded.thumb_blob_hash,
        custom_title = CASE WHEN items.deleted_at IS NULL THEN items.custom_title END,
        history_removed_at = NULL, deleted_at = NULL";
        tx.execute(
            sql,
            named_params! {
                ":id": id,
                ":kind": self.kind.key(),
                ":hash": hash.as_bytes(),
                ":preview": self.preview,
                ":search": self.search,
                ":meta": self.meta.to_string(),
                ":inline": self.inline,
                ":payload": blobs.payload,
                ":rich": blobs.rich,
                ":thumb": blobs.thumb,
                ":app": s.source_app_id,
                ":name": s.source_app_name,
                ":bytes": self.byte_size as i64,
                ":stamp": stamp,
                ":device": device,
            },
        )?;
        Ok(())
    }
}

#[derive(Default)]
pub(crate) struct LinkUpdate {
    pub title: Option<String>,
    pub favicon: Option<String>,
    pub thumbnail: Option<String>,
    pub no_cover_declared: bool,
}

pub(crate) fn update_link(
    tx: &Transaction<'_>,
    blobs: &Blobs,
    version: &ContentVersion,
    body: String,
    update: LinkUpdate,
) -> Result<CardSummary> {
    version.check(tx)?;
    let id = &version.id;
    let title = update.title.as_deref().map(capture::preview);
    let search = searchable(body, title.as_deref());
    let sql =
        "UPDATE items SET meta_json = json_set(meta_json, '$.title', ?, '$.favicon_blob_hash', ?, '$.no_cover_declared', ?),
               thumb_blob_hash = coalesce(thumb_blob_hash, ?),
               search_text = ? WHERE id = ? AND kind='link' AND deleted_at IS NULL";
    if tx.execute(
        sql,
        params![
            title,
            update.favicon,
            update.no_cover_declared,
            update.thumbnail,
            search,
            id
        ],
    )? == 0
    {
        return Err(PasteError::NotFound);
    }
    query::by_id(tx, blobs, id)
}

pub(crate) fn expire(tx: &Transaction<'_>, now: i64) -> Result<usize> {
    let cutoff = settings(tx)?.retention_policy.millis().map(|ttl| now - ttl);
    match cutoff {
        Some(cutoff) => collect_items(tx, Some(cutoff), now),
        None => Ok(tx.execute("DELETE FROM items WHERE deleted_at IS NOT NULL", [])?),
    }
}

fn collect_items(tx: &Transaction<'_>, cutoff: Option<i64>, now: i64) -> Result<usize> {
    let removed = tx.execute(
        "DELETE FROM items WHERE deleted_at IS NOT NULL OR
        ((?1 IS NULL OR updated_at<=?1) AND NOT EXISTS
         (SELECT 1 FROM pinboard_items WHERE item_id=items.id))",
        [cutoff],
    )?;
    let hidden = tx.execute(
        "UPDATE items SET history_removed_at=?2 WHERE
        history_removed_at IS NULL AND (?1 IS NULL OR updated_at<=?1)",
        params![cutoff, now],
    )?;
    Ok(removed + hidden)
}

pub(crate) fn with_durable_deletes(
    db: &mut Connection,
    operation: impl FnOnce(&mut Connection) -> Result<()>,
) -> Result<()> {
    let result = (|| {
        db.execute_batch("PRAGMA synchronous=FULL")?;
        #[cfg(target_os = "macos")]
        db.execute_batch("PRAGMA fullfsync=ON")?;
        operation(db)
    })();
    #[cfg(target_os = "macos")]
    let result = result.and(db.execute_batch("PRAGMA fullfsync=OFF").map_err(Into::into));
    result.and(
        db.execute_batch("PRAGMA synchronous=NORMAL")
            .map_err(Into::into),
    )
}

pub(crate) fn item_count(db: &Connection) -> Result<u64> {
    let count: i64 = db.query_row(
        "SELECT COUNT(*) FROM items WHERE deleted_at IS NULL AND history_removed_at IS NULL",
        [],
        |row| row.get(0),
    )?;
    Ok(count.max(0) as u64)
}

pub(crate) fn database_bytes(dir: &Path) -> Result<u64> {
    let mut total = 0u64;
    for name in [DATABASE, "paste.sqlite3-wal", "paste.sqlite3-shm"] {
        match std::fs::metadata(dir.join(name)) {
            Ok(metadata) if metadata.is_file() => {
                total = total.saturating_add(metadata.len());
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(total)
}

pub(crate) fn compact(db: &Connection) -> Result<()> {
    db.execute_batch("VACUUM; PRAGMA wal_checkpoint(TRUNCATE);")?;
    Ok(())
}

pub(crate) fn live_blob_hashes(db: &Connection) -> Result<HashSet<String>> {
    let sql = "SELECT payload_blob_hash FROM items WHERE payload_blob_hash IS NOT NULL
        UNION ALL SELECT rich_payload_blob_hash FROM items WHERE rich_payload_blob_hash IS NOT NULL
        UNION ALL SELECT thumb_blob_hash FROM items WHERE thumb_blob_hash IS NOT NULL
        UNION ALL SELECT json_extract(meta_json, '$.favicon_blob_hash') FROM items
            WHERE kind = 'link' AND json_extract(meta_json, '$.favicon_blob_hash') IS NOT NULL";
    let hashes = db
        .prepare(sql)?
        .query_map([], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    Ok(hashes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_database_starts_at_v7_and_reopens_without_rebuilding() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(DATABASE);
        let db = open(dir.path()).unwrap();
        assert_eq!(
            db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            7
        );
        db.execute("UPDATE config SET paused_until=123 WHERE id=1", [])
            .unwrap();
        drop(db);
        let before = std::fs::read(&path).unwrap();
        let reopened = open(dir.path()).unwrap();
        assert_eq!(
            reopened
                .query_row("SELECT paused_until FROM config", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            123
        );
        drop(reopened);
        assert!(std::fs::read(path).unwrap() == before);
    }

    #[test]
    fn unversioned_data_and_unsupported_versions_are_rejected_without_writes() {
        for version in [0, 1, 2, 3, 4, 5, 6, 8, -1] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join(DATABASE);
            let db = Connection::open(&path).unwrap();
            db.execute_batch(
                "CREATE TABLE existing(data TEXT); INSERT INTO existing VALUES('keep');",
            )
            .unwrap();
            db.pragma_update(None, "user_version", version).unwrap();
            drop(db);
            let before = std::fs::read(&path).unwrap();
            assert!(
                matches!(open(dir.path()), Err(PasteError::UnsupportedSchema(found)) if found == version),
                "unexpected result for version {version}"
            );
            assert!(
                std::fs::read(path).unwrap() == before,
                "modified version {version}"
            );
        }
    }

    #[test]
    fn incomplete_v7_is_rejected_without_repairing_or_resetting_it() {
        for ddl in [
            "DROP TABLE pinboard_items",
            "DROP TABLE items_fts",
            "DROP TABLE image_text_fts",
            "DROP INDEX image_text_pending",
            "DROP INDEX image_text_retries",
            "DROP TRIGGER items_insert",
            "DROP TRIGGER image_text_purge",
            "DELETE FROM config",
            "UPDATE config SET settings='invalid'",
        ] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join(DATABASE);
            let db = open(dir.path()).unwrap();
            db.execute_batch(ddl).unwrap();
            drop(db);
            let before = std::fs::read(&path).unwrap();
            assert!(
                open(dir.path()).is_err(),
                "accepted incomplete schema after {ddl}"
            );
            assert!(
                std::fs::read(path).unwrap() == before,
                "modified schema after {ddl}"
            );
        }
    }

    #[test]
    fn failed_compaction_still_sweeps_orphans_and_notifies_after_clear() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        #[derive(Default)]
        struct Events(AtomicUsize);
        impl EngineEventListener for Events {
            fn on_item_updated(&self, _: CardSummary, _: ItemUpdateCause) {}
            fn on_history_changed(&self) {
                self.0.fetch_add(1, Ordering::SeqCst);
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let events = Arc::new(Events::default());
        let engine = PasteEngine::open(dir.path(), "test", Some(events.clone())).unwrap();
        let insert = |text: String| {
            let path = engine
                .blobs
                .path(&blake3::hash(text.as_bytes()).to_hex())
                .unwrap();
            let IngestResult::Inserted(card) = engine
                .ingest(RawClipboardSnapshot {
                    text: Some(text),
                    ..Default::default()
                })
                .unwrap()
            else {
                panic!("expected a new card")
            };
            assert!(path.exists());
            (card, path)
        };
        let (saved, retained) = insert("保留".repeat(8_000));
        let (_, orphan) = insert("清理".repeat(8_000));
        engine
            .create_pinboard_with_item("资料", PinboardColor::Green, Some(&saved.id))
            .unwrap();
        let before = events.0.load(Ordering::SeqCst);
        let result = engine.collect_history(true, || {
            assert!(!orphan.exists());
            assert!(retained.exists());
            Err(PasteError::Storage("disk full".into()))
        });
        assert!(matches!(result, Err(PasteError::Storage(message)) if message == "disk full"));
        assert_eq!(events.0.load(Ordering::SeqCst), before + 1);
        assert!(engine.load_item_detail(&saved.id).is_ok());
    }

    #[test]
    fn delete_sync_settings_are_restored_after_sweep_error() {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(dir.path()).unwrap();
        let pragma =
            |db: &Connection, name| db.query_row(name, [], |r| r.get::<_, i64>(0)).unwrap();
        let failure = with_durable_deletes(&mut db, |db| {
            assert_eq!(pragma(db, "PRAGMA synchronous"), 2);
            #[cfg(target_os = "macos")]
            assert_eq!(pragma(db, "PRAGMA fullfsync"), 1);
            Err(PasteError::NotFound)
        });
        assert!(matches!(failure, Err(PasteError::NotFound)));
        assert_eq!(pragma(&db, "PRAGMA synchronous"), 1);
        #[cfg(target_os = "macos")]
        assert_eq!(pragma(&db, "PRAGMA fullfsync"), 0);
    }
}
