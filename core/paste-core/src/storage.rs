use crate::{
    blob::Blobs,
    capture::{self, Prepared},
    query, *,
};
use rusqlite::{
    Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior, named_params,
    params,
};
use std::{collections::HashSet, path::Path};

const DATABASE: &str = "paste.sqlite3";

pub(crate) fn open_reader(dir: &Path) -> Result<Connection> {
    Ok(Connection::open_with_flags(
        dir.join(DATABASE),
        OpenFlags::SQLITE_OPEN_READ_ONLY,
    )?)
}

pub(crate) fn open(dir: &Path) -> Result<Connection> {
    let mut db = Connection::open(dir.join(DATABASE))?;
    db.execute_batch(
        "PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;",
    )?;
    db.set_transaction_behavior(TransactionBehavior::Immediate);
    initialize_schema(&mut db)?;
    Ok(db)
}

fn initialize_schema(db: &mut Connection) -> Result<()> {
    let tx = db.transaction()?;
    let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if version != 6 {
        migrate_schema(&tx, version)?;
        tx.execute_batch("PRAGMA user_version=6;")?;
    }
    Ok(tx.commit()?)
}

fn migrate_schema(tx: &Transaction<'_>, version: i64) -> Result<()> {
    match version {
        0..=4 => migrate_image_text(tx, version),
        // v5 stored individual scalars without the original text. Let the normal
        // background queue rebuild its derived index using the new token format.
        5 => image_text::reset_index(tx),
        _ => Err(PasteError::Storage(format!(
            "unsupported schema version {version}"
        ))),
    }
}

fn migrate_image_text(tx: &Transaction<'_>, version: i64) -> Result<()> {
    if version < 4 {
        migrate_to_v3(tx, version)?;
        tx.execute_batch(include_str!("schema_v4.sql"))?;
    }
    tx.execute_batch(include_str!("schema_v5.sql"))?;
    if version == 4 {
        image_text::migrate_v4(tx)?;
    }
    Ok(())
}

fn migrate_to_v3(tx: &Transaction<'_>, version: i64) -> Result<()> {
    match version {
        0 => tx.execute_batch(include_str!("schema.sql"))?,
        1 => {
            migrate_v1(tx)?;
            migrate_v2(tx)?;
        }
        2 => migrate_v2(tx)?,
        _ => (),
    }
    Ok(())
}

fn migrate_v1(tx: &Transaction<'_>) -> Result<()> {
    tx.execute_batch(
        "DROP TRIGGER items_insert; DROP TRIGGER items_update;
                DROP TRIGGER items_delete; DROP TABLE items_fts;
                DROP INDEX items_recent; DROP INDEX items_kind_recent; DROP INDEX items_app_recent;
                ALTER TABLE items RENAME TO items_v1;",
    )?;
    tx.execute_batch(include_str!("schema.sql"))?;
    // Preserve all v1 columns, including tombstones. The insert trigger rebuilds live FTS rows.
    tx.execute_batch("INSERT INTO items (seq, id, kind, fingerprint, preview_text, search_text,
                meta_json, inline_text, payload_blob_hash, rich_payload_blob_hash, thumb_blob_hash,
                source_app_id, source_app_name, byte_size, created_at, updated_at, deleted_at, origin_device_id)
                SELECT rowid, id, kind, fingerprint, preview_text, search_text, meta_json, inline_text,
                payload_blob_hash, rich_payload_blob_hash, thumb_blob_hash, source_app_id, source_app_name,
                byte_size, created_at, updated_at, deleted_at, origin_device_id FROM items_v1;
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
    tx.execute_batch("PRAGMA user_version=3;")?;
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
    Ok(tx.execute("DELETE FROM items", [])?)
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
            "UPDATE items SET updated_at=?, source_app_id=?, source_app_name=?, deleted_at=NULL WHERE id=?",
            params![stamp, s.source_app_id, s.source_app_name, self.id],
        )?;
        Ok(self.result(query::by_id(tx, blobs, &self.id)?))
    }

    fn result(&self, card: CardSummary) -> IngestResult {
        if self.deleted {
            IngestResult::Inserted(card)
        } else {
            IngestResult::Bumped(card)
        }
    }
}

pub(crate) enum CaptureData<'a> {
    ExistingImage(String),
    Prepared(Prepared<'a>),
}

pub(crate) fn thumbnail_hash(db: &Connection, hash: &blake3::Hash) -> Result<Option<String>> {
    Ok(db
        .query_row(
            "SELECT thumb_blob_hash FROM items WHERE fingerprint=?",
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
    if let Some(old) = &old
        && (!old.image
            || matches!(&data, CaptureData::ExistingImage(hash) if old.thumb.as_ref() == Some(hash)))
    {
        return old.bump(tx, blobs, s, now).map(Some);
    }
    let CaptureData::Prepared(item) = data else {
        return Ok(None);
    };
    let id = old
        .as_ref()
        .map_or_else(|| uuid::Uuid::now_v7().to_string(), |p| p.id.clone());
    let stamp = newest_time(tx, &id, now)?;
    let card = item.write(tx, blobs, device, s, hash, (stamp, &id))?;
    Ok(Some(match old {
        Some(previous) => previous.result(card),
        None => IngestResult::Inserted(card),
    }))
}

impl Prepared<'_> {
    fn write(
        &self,
        tx: &Transaction<'_>,
        blobs: &Blobs,
        device: &str,
        s: &RawClipboardSnapshot,
        hash: &blake3::Hash,
        sort_key: (i64, &str),
    ) -> Result<CardSummary> {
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
        thumb_blob_hash = excluded.thumb_blob_hash, deleted_at = NULL";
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
                ":payload": blobs.put_optional(self.payload)?,
                ":rich": blobs.put_optional(self.rich)?,
                ":thumb": blobs.put_optional(self.thumb.as_deref())?,
                ":app": s.source_app_id,
                ":name": s.source_app_name,
                ":bytes": self.byte_size as i64,
                ":stamp": stamp,
                ":device": device,
            },
        )?;
        query::by_id(tx, blobs, id)
    }
}

pub(crate) fn update_link(
    tx: &Transaction<'_>,
    blobs: &Blobs,
    id: &str,
    title: Option<String>,
    favicon: Option<String>,
) -> Result<CardSummary> {
    let card = query::by_id(tx, blobs, id)?;
    if card.kind != ItemKind::Link {
        return Err(PasteError::InvalidInput("expected a link".into()));
    }
    if let Some(hash) = &favicon
        && !blobs.path(hash)?.is_file()
    {
        return Err(PasteError::InvalidInput("favicon blob is missing".into()));
    }
    let detail::Snapshot::Ready(ItemDetail::Link { url, .. }) = detail::load(tx, blobs, id)? else {
        unreachable!("link metadata")
    };
    let title = title.as_deref().map(capture::preview);
    let search = searchable(capture::indexed_body(&url), title.as_deref());
    let sql =
        "UPDATE items SET meta_json = json_set(meta_json, '$.title', ?, '$.favicon_blob_hash', ?),
               search_text = ? WHERE id = ?";
    tx.execute(sql, params![title, favicon, search, id])?;
    query::by_id(tx, blobs, id)
}

pub(crate) fn expire(tx: &Transaction<'_>, now: i64) -> Result<usize> {
    let cutoff = settings(tx)?.retention_policy.millis().map(|ttl| now - ttl);
    Ok(tx.execute(
        "DELETE FROM items WHERE deleted_at IS NOT NULL OR updated_at<=?",
        [cutoff],
    )?)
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
        "SELECT COUNT(*) FROM items WHERE deleted_at IS NULL",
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

/// Take the SQLite writer lock *after* committing deletions, so rollbacks cannot
/// restore references to removed files and other handles cannot race the sweep.
pub(crate) fn sweep(db: &mut Connection, blobs: &Blobs) -> Result<()> {
    let tx = db.transaction()?;
    let sql = "SELECT payload_blob_hash FROM items WHERE payload_blob_hash IS NOT NULL
        UNION ALL SELECT rich_payload_blob_hash FROM items WHERE rich_payload_blob_hash IS NOT NULL
        UNION ALL SELECT thumb_blob_hash FROM items WHERE thumb_blob_hash IS NOT NULL
        UNION ALL SELECT json_extract(meta_json, '$.favicon_blob_hash') FROM items
            WHERE kind = 'link' AND json_extract(meta_json, '$.favicon_blob_hash') IS NOT NULL";
    let hashes: HashSet<String> = tx
        .prepare(sql)?
        .query_map([], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    blobs.sweep(&hashes)?;
    tx.commit()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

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
