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

const SCHEMA: &str = concat!(include_str!("schema.sql"), "\n", include_str!("search.sql"));

pub(crate) fn open_reader(dir: &Path) -> Result<Connection> {
    let db = Connection::open_with_flags(dir.join(DATABASE), OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    register_functions(&db)?;
    Ok(db)
}

pub(crate) fn open(dir: &Path) -> Result<Connection> {
    let mut db = Connection::open(dir.join(DATABASE))?;
    db.execute_batch(
        "PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;",
    )?;
    db.set_transaction_behavior(TransactionBehavior::Immediate);
    register_functions(&db)?;
    initialize_schema(&mut db)?;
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
    if version != 7 {
        migrate_schema(&tx, version)?;
        validate_schema(&tx)?;
        tx.execute_batch("PRAGMA user_version=7;")?;
    }
    Ok(tx.commit()?)
}

fn validate_schema(tx: &Transaction<'_>) -> Result<()> {
    // Validate both sides before marking the transaction complete, including
    // structures reused without a rebuild on their respective branches.
    tx.prepare(
        "SELECT p.id,p.name,p.color,p.position,p.created_at,p.updated_at,
                    pi.item_id,pi.position,pi.added_at FROM pinboards p
                    JOIN pinboard_items pi ON p.id=pi.pinboard_id",
    )?;
    tx.prepare("SELECT search_text,custom_title FROM items_fts")?;
    tx.prepare("SELECT image_text_revision FROM config")?;
    tx.prepare("SELECT terms FROM image_text_fts")?;
    tx.prepare(image_text::NEXT_JOB_SQL)?;
    Ok(())
}

// v4 and v5 were independently assigned on the pinboard and OCR branches.
// Resolve the fork once, in the migration transaction. All runtime queries use v7.
fn migrate_schema(tx: &Transaction<'_>, version: i64) -> Result<()> {
    match version {
        0 => tx.execute_batch(SCHEMA)?,
        1 => migrate_v1(tx)?,
        2 | 3 => migrate_existing_items(tx, version)?,
        4..=6 => return upgrade_fork(tx, version),
        _ => {
            return Err(PasteError::Storage(format!(
                "unsupported schema version {version}"
            )));
        }
    }
    install_ocr(tx)
}

fn upgrade_fork(tx: &Transaction<'_>, version: i64) -> Result<()> {
    if is_legacy_ocr(tx, version)? {
        return upgrade_from_ocr(tx, version);
    }
    // Pinboard v4 indexed the display title without Unicode normalization.
    if version == 4 {
        drop_legacy_fts(tx)?;
        tx.execute_batch(include_str!("search.sql"))?;
    }
    install_ocr(tx)
}

fn install_ocr(tx: &Transaction<'_>) -> Result<()> {
    Ok(tx.execute_batch(concat!(
        include_str!("schema_v4.sql"),
        "\n",
        include_str!("schema_v5.sql")
    ))?)
}

fn upgrade_from_ocr(tx: &Transaction<'_>, version: i64) -> Result<()> {
    migrate_existing_items(tx, version)?;
    match version {
        4 => {
            tx.execute_batch(include_str!("schema_v5.sql"))?;
            image_text::migrate_v4(tx)?;
        }
        // The old contentless v5 tokens cannot be decoded. Requeue only those images.
        5 => image_text::reset_index(tx)?,
        _ => (),
    }
    Ok(())
}

fn is_legacy_ocr(tx: &Transaction<'_>, version: i64) -> Result<bool> {
    let (boards, ocr): (i64, i64) = tx.query_row(
        "SELECT sum(name IN ('history_removed_at','custom_title')),
         sum(name IN ('image_text_state','image_generation','image_text_retry_at'))
         FROM pragma_table_info('items')",
        [],
        |row| row.try_into(),
    )?;
    match (version, boards, ocr) {
        (4 | 5, 2, 0) => Ok(false),
        (4, 0, 2) | (5 | 6, 0, 3) => Ok(true),
        _ => Err(PasteError::Storage(format!(
            "unknown schema layout for version {version}"
        ))),
    }
}

fn migrate_existing_items(tx: &Transaction<'_>, version: i64) -> Result<()> {
    drop_legacy_fts(tx)?;
    tx.execute_batch(
        "ALTER TABLE items ADD COLUMN history_removed_at INTEGER;
        ALTER TABLE items ADD COLUMN custom_title TEXT;
        UPDATE items SET history_removed_at=deleted_at WHERE deleted_at IS NOT NULL;",
    )?;
    if version == 2 {
        migrate_v2(tx)?;
    }
    Ok(tx.execute_batch(SCHEMA)?)
}

fn drop_legacy_fts(tx: &Transaction<'_>) -> Result<()> {
    Ok(tx.execute_batch(
        "DROP TRIGGER items_insert; DROP TRIGGER items_update;
        DROP TRIGGER items_delete; DROP TABLE items_fts;",
    )?)
}

fn migrate_v1(tx: &Transaction<'_>) -> Result<()> {
    drop_legacy_fts(tx)?;
    tx.execute_batch(
        "DROP INDEX items_recent; DROP INDEX items_kind_recent; DROP INDEX items_app_recent;
                ALTER TABLE items RENAME TO items_v1;",
    )?;
    tx.execute_batch(SCHEMA)?;
    copy_v1_items(tx)?;
    migrate_v2(tx)
}

fn copy_v1_items(tx: &Transaction<'_>) -> Result<()> {
    // Preserve all v1 columns, including tombstones.
    tx.execute_batch("INSERT INTO items (seq, id, kind, fingerprint, preview_text, search_text,
                meta_json, inline_text, payload_blob_hash, rich_payload_blob_hash, thumb_blob_hash,
                source_app_id, source_app_name, byte_size, created_at, updated_at, deleted_at, history_removed_at, origin_device_id)
                SELECT rowid, id, kind, fingerprint, preview_text, search_text, meta_json, inline_text,
                payload_blob_hash, rich_payload_blob_hash, thumb_blob_hash, source_app_id, source_app_name,
                byte_size, created_at, updated_at, deleted_at, deleted_at, origin_device_id FROM items_v1;
                DROP TABLE items_v1;")?;
    Ok(())
}

/// Remove legacy `source_app_name` segments from `search_text` so free-text queries
/// match item content only, while source app filtering uses explicit `source_app_ids`.
fn migrate_v2(tx: &Transaction<'_>) -> Result<()> {
    let rows: Vec<(i64, String, String, Option<String>)> = {
        let mut stmt = tx.prepare(
            "SELECT seq, search_text, source_app_name, json_extract(meta_json, '$.title') FROM items",
        )?;
        stmt.query_map([], |row| row.try_into())?
            .collect::<rusqlite::Result<_>>()?
    };
    let mut update = tx.prepare("UPDATE items SET search_text = ? WHERE seq = ?")?;
    for (seq, search_text, app_name, title) in rows {
        let cleaned = strip_legacy_app_from_search(&search_text, &app_name, title.as_deref());
        if cleaned != search_text {
            update.execute(params![cleaned, seq])?;
        }
    }
    Ok(())
}

fn strip_legacy_app_from_search(search_text: &str, app_name: &str, title: Option<&str>) -> String {
    let normalized_app = capture::normalize(app_name);
    if let Some(title) = title {
        let normalized_title = capture::normalize(title);
        let legacy_suffix = format!("\n{normalized_app}\n{normalized_title}");
        if let Some(prefix) = search_text.strip_suffix(&legacy_suffix) {
            return searchable(prefix.to_string(), Some(title));
        }
    }
    let legacy_tail = format!("\n{normalized_app}");
    if let Some(prefix) = search_text.strip_suffix(&legacy_tail) {
        return prefix.to_string();
    }
    search_text.to_string()
}

pub(crate) fn settings(db: &Connection) -> Result<Settings> {
    let json: String = db.query_row("SELECT settings FROM config WHERE id=1", [], |r| r.get(0))?;
    Ok(serde_json::from_str(&json)?)
}

pub(crate) fn monitor_state(db: &Connection, now: i64) -> Result<MonitorState> {
    let (json, paused, image_text_revision): (String, bool, i64) = db.query_row(
        "SELECT settings, coalesce(paused_until>?,0), image_text_revision FROM config WHERE id=1",
        [now],
        |row| row.try_into(),
    )?;
    Ok(MonitorState {
        settings: serde_json::from_str(&json)?,
        paused,
        image_text_revision,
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

pub(crate) fn update_link(
    tx: &Transaction<'_>,
    blobs: &Blobs,
    id: &str,
    body: String,
    title: Option<String>,
    favicon: Option<String>,
) -> Result<CardSummary> {
    let title = title.as_deref().map(capture::preview);
    let search = searchable(body, title.as_deref());
    let sql =
        "UPDATE items SET meta_json = json_set(meta_json, '$.title', ?, '$.favicon_blob_hash', ?),
               search_text = ? WHERE id = ? AND kind='link' AND deleted_at IS NULL";
    if tx.execute(sql, params![title, favicon, search, id])? == 0 {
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
