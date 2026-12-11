use crate::{blob::Blobs, capture::normalize, *};
use rusqlite::{Connection, Row, params_from_iter, types::Value};

const CARD_FIELDS: &str = "i.id, i.preview_text,
    CASE WHEN i.kind='files' THEN json_remove(i.meta_json,'$.paths') ELSE i.meta_json END,
    i.thumb_blob_hash,i.source_app_id,i.source_app_name,i.byte_size,i.created_at,i.updated_at";

fn card(row: &Row<'_>, blobs: &Blobs) -> Result<CardSummary> {
    type CardRow = (
        String,
        String,
        String,
        Option<String>,
        String,
        String,
        i64,
        i64,
        i64,
    );
    let (
        id,
        preview_text,
        json,
        thumb,
        source_app_id,
        source_app_name,
        bytes,
        created_at,
        updated_at,
    ): CardRow = row.try_into()?;
    let metadata: CardMetadata = serde_json::from_str(&json)?;
    Ok(CardSummary {
        id,
        kind: metadata.kind(),
        preview_text,
        metadata,
        thumbnail_path: thumb.map(|hash| blobs.path(&hash)).transpose()?,
        source_app_id,
        source_app_name,
        byte_size: bytes as u64,
        created_at,
        updated_at,
    })
}

pub(crate) fn by_id(db: &Connection, blobs: &Blobs, id: &str) -> Result<CardSummary> {
    let mut stmt = db.prepare_cached(&format!(
        "SELECT {CARD_FIELDS} FROM items i WHERE id=? AND deleted_at IS NULL"
    ))?;
    let mut rows = stmt.query([id])?;
    card(rows.next()?.ok_or(PasteError::NotFound)?, blobs)
}

fn in_clause(
    sql: &mut String,
    args: &mut Vec<Value>,
    column: &str,
    values: impl ExactSizeIterator<Item = String>,
) {
    if values.len() > 0 {
        let placeholders = std::iter::repeat_n("?", values.len())
            .collect::<Vec<_>>()
            .join(",");
        sql.push_str(&format!(" AND {column} IN ({placeholders})"));
        args.extend(values.map(Value::Text));
    }
}

fn search_clause(sql: &mut String, args: &mut Vec<Value>, term: String) {
    match term.chars().take(3).count() {
        0 => {}
        1 | 2 => {
            sql.push_str(" AND instr(i.search_text,?)>0");
            args.push(term.into());
        }
        _ => {
            // Keep the outer loop on the chronological index. SQLite materializes
            // the FTS rowids once, then can stop as soon as this page is full.
            // Unary + disqualifies seq as the outer lookup index.
            sql.push_str(" AND +i.seq IN (SELECT rowid FROM items_fts WHERE items_fts MATCH ?)");
            args.push(format!("\"{}\"", term.replace('"', "\"\"")).into());
        }
    }
}

pub(crate) fn page(db: &Connection, blobs: &Blobs, f: QueryFilter) -> Result<CardPage> {
    let term = normalize(f.query.as_deref().unwrap_or_default());
    let mut sql = format!("SELECT {CARD_FIELDS} FROM items i WHERE i.deleted_at IS NULL");
    let mut args = Vec::new();
    search_clause(&mut sql, &mut args, term);
    in_clause(
        &mut sql,
        &mut args,
        "i.kind",
        f.kinds.iter().map(|v| v.key().into()),
    );
    in_clause(
        &mut sql,
        &mut args,
        "i.source_app_id",
        f.source_app_ids.into_iter(),
    );
    if let Some(c) = f.cursor {
        sql.push_str(" AND (i.updated_at,i.id)<(?,?)");
        args.extend([c.updated_at.into(), c.id.into()]);
    }
    sql.push_str(" ORDER BY i.updated_at DESC,i.id DESC LIMIT ?");
    args.push((i64::from(f.limit) + 1).into());
    let mut stmt = db.prepare_cached(&sql)?;
    let mut rows = stmt.query(params_from_iter(args))?;
    let mut items = Vec::new();
    while let Some(row) = rows.next()? {
        if items.len() == f.limit as usize {
            let next_cursor = items.last().map(|c: &CardSummary| CardCursor {
                updated_at: c.updated_at,
                id: c.id.clone(),
            });
            return Ok(CardPage { items, next_cursor });
        }
        items.push(card(row, blobs)?);
    }
    Ok(CardPage {
        items,
        next_cursor: None,
    })
}

pub(crate) fn apps(db: &Connection) -> Result<Vec<SourceAppSummary>> {
    // Index skip-scan over `items_app_recent(source_app_id, updated_at DESC, id DESC)
    // WHERE deleted_at IS NULL` avoids full-table counting on large histories.
    let sql = "WITH RECURSIVE app_ids(id) AS (
        SELECT MIN(source_app_id)
        FROM items
        WHERE deleted_at IS NULL AND source_app_id > ''
        UNION ALL
        SELECT (
            SELECT MIN(source_app_id)
            FROM items
            WHERE deleted_at IS NULL AND source_app_id > app_ids.id
        )
        FROM app_ids
        WHERE app_ids.id IS NOT NULL
    )
    SELECT
        a.id,
        (
            SELECT i.source_app_name
            FROM items i
            WHERE i.deleted_at IS NULL AND i.source_app_id = a.id
            ORDER BY i.updated_at DESC, i.id DESC
            LIMIT 1
        ) AS name,
        (
            SELECT i.updated_at
            FROM items i
            WHERE i.deleted_at IS NULL AND i.source_app_id = a.id
            ORDER BY i.updated_at DESC, i.id DESC
            LIMIT 1
        ) AS last_used
    FROM app_ids a
    WHERE a.id IS NOT NULL
    ORDER BY last_used DESC, name, a.id";
    let mut stmt = db.prepare_cached(sql)?;
    Ok(stmt
        .query_map([], |row| {
            Ok(SourceAppSummary {
                id: row.get(0)?,
                name: row.get(1)?,
                count: 0,
            })
        })?
        .collect::<rusqlite::Result<_>>()?)
}
