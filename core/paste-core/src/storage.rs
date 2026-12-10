use crate::{
    blob::Blobs,
    capture::{self, Content},
    query, *,
};
use rusqlite::{
    Connection, OptionalExtension, Transaction, TransactionBehavior, named_params, params,
};
use std::{collections::HashSet, path::Path};

pub(crate) fn open(dir: &Path) -> Result<Connection> {
    let mut db = Connection::open(dir.join("paste.sqlite3"))?;
    db.execute_batch(
        "PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;",
    )?;
    db.set_transaction_behavior(TransactionBehavior::Immediate);
    let tx = db.transaction()?;
    let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    match version {
        0 => tx.execute_batch(include_str!("schema.sql"))?,
        1 => {}
        _ => {
            return Err(PasteError::Storage(format!(
                "unsupported schema version {version}"
            )));
        }
    }
    tx.commit()?;
    Ok(db)
}

pub(crate) fn settings(db: &Connection) -> Result<Settings> {
    let json: String = db.query_row("SELECT settings FROM config WHERE id=1", [], |r| r.get(0))?;
    Ok(serde_json::from_str(&json)?)
}
pub(crate) fn paused(db: &Connection, now: i64) -> Result<bool> {
    Ok(db.query_row(
        "SELECT coalesce(paused_until>?,0) FROM config WHERE id=1",
        [now],
        |r| r.get(0),
    )?)
}

struct Previous {
    id: String,
    deleted: bool,
    title: Option<String>,
}

fn previous(db: &Connection, hash: &blake3::Hash) -> Result<Option<Previous>> {
    let sql = "SELECT id, deleted_at IS NOT NULL, json_extract(meta_json, '$.title')
               FROM items WHERE fingerprint = ?";
    Ok(db
        .query_row(sql, [hash.as_bytes()], |row| {
            let (id, deleted, title) = row.try_into()?;
            Ok(Previous { id, deleted, title })
        })
        .optional()?)
}

/// Re-copying an older UUID in the same millisecond must outrank newer UUIDs.
fn newest_time(db: &Connection, id: &str, now: i64) -> Result<i64> {
    let sql = "SELECT updated_at, id FROM items WHERE deleted_at IS NULL
               ORDER BY updated_at DESC, id DESC LIMIT 1";
    let top: Option<(i64, String)> = db.query_row(sql, [], |row| row.try_into()).optional()?;
    Ok(top.map_or(now, |(ts, top_id)| {
        now.max(ts + i64::from(id <= top_id.as_str()))
    }))
}

fn searchable(mut body: String, app: &str, title: Option<&str>) -> String {
    for s in std::iter::once(app).chain(title) {
        body.push('\n');
        body.push_str(&capture::normalize(s));
    }
    body
}

pub(crate) fn ingest(
    tx: &Transaction<'_>,
    blobs: &Blobs,
    device: &str,
    s: &RawClipboardSnapshot,
    now: i64,
    settings: &Settings,
) -> Result<IngestResult> {
    if let Some(reason) = capture::ignore(s, settings, paused(tx, now)?) {
        return Ok(IngestResult::Ignored(reason));
    }
    let Some(content) = Content::select(s) else {
        return Ok(IngestResult::Ignored(IgnoreReason::Empty));
    };
    save(tx, blobs, device, s, content, now)
}

fn save(
    tx: &Transaction<'_>,
    blobs: &Blobs,
    device: &str,
    s: &RawClipboardSnapshot,
    content: Content<'_>,
    now: i64,
) -> Result<IngestResult> {
    let hash = content.fingerprint();
    let old = previous(tx, &hash)?;
    let id = old
        .as_ref()
        .map_or_else(|| uuid::Uuid::now_v7().to_string(), |p| p.id.clone());
    let stamp = newest_time(tx, &id, now)?;
    let item = content.prepare(blobs)?;
    let search = searchable(
        item.search,
        &s.source_app_name,
        old.as_ref().and_then(|p| p.title.as_deref()),
    );
    let sql = "INSERT INTO items (
        id, kind, fingerprint, preview_text, search_text, meta_json, inline_text, payload_blob_hash,
        rich_payload_blob_hash, thumb_blob_hash, source_app_id, source_app_name, byte_size,
        created_at, updated_at, origin_device_id
    ) VALUES (
        :id, :kind, :hash, :preview, :search, :meta, :inline, :payload,
        :rich, :thumb, :app, :name, :bytes, :stamp, :stamp, :device
    ) ON CONFLICT(fingerprint) DO UPDATE SET
        updated_at = excluded.updated_at, source_app_id = excluded.source_app_id,
        source_app_name = excluded.source_app_name, search_text = excluded.search_text,
        deleted_at = NULL";
    tx.execute(
        sql,
        named_params! {
            ":id": id,
            ":kind": item.kind.key(),
            ":hash": hash.as_bytes(),
            ":preview": item.preview,
            ":search": search,
            ":meta": item.meta.to_string(),
            ":inline": item.inline,
            ":payload": item.payload,
            ":rich": item.rich,
            ":thumb": item.thumb,
            ":app": s.source_app_id,
            ":name": s.source_app_name,
            ":bytes": item.byte_size as i64,
            ":stamp": stamp,
            ":device": device,
        },
    )?;
    let card = query::by_id(tx, blobs, &id)?;
    Ok(if old.is_some_and(|p| !p.deleted) {
        IngestResult::Bumped(card)
    } else {
        IngestResult::Inserted(card)
    })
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
    let search = searchable(
        capture::indexed_body(&url),
        &card.source_app_name,
        title.as_deref(),
    );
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
