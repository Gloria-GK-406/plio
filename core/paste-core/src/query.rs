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

fn search_clause(sql: &mut String, args: &mut Vec<Value>, filter: &QueryFilter, term: String) {
    if term.is_empty() {
        return;
    }
    let images = term.len() <= capture::INDEXED_BODY_BYTES
        && (filter.kinds.is_empty() || filter.kinds.contains(&ItemKind::Image));
    if images {
        // Bound the first posting list for frequent phrases. The chronological scan can
        // stop after one page without expanding every matching image in the archive.
        sql.insert_str(0, "WITH image_hits AS MATERIALIZED (
            SELECT rowid FROM image_text_fts WHERE image_text_fts MATCH :ocr ORDER BY rowid DESC LIMIT 256
        ), boundary AS (SELECT min(rowid) AS oldest FROM image_hits HAVING count(*)=256) ");
        // The CTE precedes the title match parameter in the SELECT list.
        args.insert(0, image_text::phrase(&term).into());
    }
    sql.push_str(" AND (");
    if term.chars().nth(2).is_none() {
        sql.push_str("instr(i.search_text,?)>0");
        args.push(term.into());
    } else {
        // Unary + keeps the outer loop on the chronological index.
        sql.push_str("+i.seq IN (SELECT rowid FROM items_fts WHERE items_fts MATCH ?)");
        args.push(format!("\"{}\"", term.replace('"', "\"\"")).into());
    }
    if images {
        // Rowids and last use can differ after a paste. Check the older postings lazily,
        // even for a card that was just brought to the front.
        sql.push_str(" OR (EXISTS(SELECT 1 FROM image_hits) AND CASE WHEN i.seq<(SELECT oldest FROM boundary)
            THEN +i.seq IN (SELECT rowid FROM image_text_fts
                WHERE rowid<(SELECT oldest FROM boundary) AND image_text_fts MATCH :ocr)
            ELSE +i.seq IN (SELECT rowid FROM image_hits) END)");
    }
    sql.push(')');
}

fn page_query(f: QueryFilter) -> (String, Vec<Value>) {
    let term = normalize(f.query.as_deref().unwrap_or_default());
    let mut args = Vec::new();
    // Links contain no whitespace. searchable() appends a newline before
    // the title. Use the indexed URL, which can exceed the preview and can
    // itself be shorter than the original URL.
    let title_only = if term.is_empty() {
        "0"
    } else {
        args.push(term.clone().into());
        "CASE WHEN i.kind='link' AND instr(i.search_text, char(10))>0
         THEN instr(substr(i.search_text, 1, instr(i.search_text, char(10))-1), ?)=0
         ELSE 0 END"
    };
    let mut sql = format!(
        "SELECT {CARD_FIELDS}, {title_only} AS title_only FROM items i WHERE i.deleted_at IS NULL"
    );
    search_clause(&mut sql, &mut args, &f, term);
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
    (sql, args)
}

pub(crate) fn page(db: &Connection, blobs: &Blobs, f: QueryFilter) -> Result<CardPage> {
    let limit = f.limit as usize;
    let (sql, args) = page_query(f);
    let mut stmt = db.prepare_cached(&sql)?;
    let mut rows = stmt.query(params_from_iter(args))?;
    let mut page = CardPage {
        items: Vec::new(),
        next_cursor: None,
        title_only_hit_ids: Vec::new(),
    };
    while let Some(row) = rows.next()? {
        if page.items.len() == limit {
            page.next_cursor = page.items.last().map(|c| CardCursor {
                updated_at: c.updated_at,
                id: c.id.clone(),
            });
            break;
        }
        let item = card(row, blobs)?;
        if row.get::<_, bool>("title_only")? {
            page.title_only_hit_ids.push(item.id.clone());
        }
        page.items.push(item);
    }
    Ok(page)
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::mpsc, thread, time::Duration};

    #[test]
    fn skip_image_index_when_no_image_can_match() {
        let uses_image_index = |kinds, length| {
            let filter = QueryFilter {
                query: Some("a".repeat(length)),
                kinds,
                ..Default::default()
            };
            let (sql, _) = page_query(filter);
            sql.contains("image_text_fts")
        };
        assert!(uses_image_index(vec![], capture::INDEXED_BODY_BYTES));
        assert!(uses_image_index(vec![ItemKind::Image], 2));
        assert!(!uses_image_index(vec![ItemKind::Text], 2));
        assert!(!uses_image_index(vec![], capture::INDEXED_BODY_BYTES + 1));
    }

    #[test]
    fn search_and_capture_use_independent_committed_snapshots() {
        let dir = tempfile::tempdir().unwrap();
        let engine = PasteEngine::open(dir.path(), "test", None).unwrap();
        engine
            .ingest(RawClipboardSnapshot {
                text: Some("original".into()),
                ..Default::default()
            })
            .unwrap();
        thread::scope(|scope| {
            let mut writer = engine.db().unwrap();
            let tx = writer.transaction().unwrap();
            tx.execute("DELETE FROM items", []).unwrap();
            let (send, receive) = mpsc::channel();
            let engine = &engine;
            let query = move || {
                engine
                    .query_cards(QueryFilter {
                        query: Some("original".into()),
                        ..Default::default()
                    })
                    .unwrap()
                    .items
                    .len()
            };
            scope.spawn(move || send.send(query()).unwrap());
            let count = receive.recv_timeout(Duration::from_secs(2));
            tx.commit().unwrap();
            drop(writer);
            assert_eq!(count.unwrap(), 1);
            assert_eq!(query(), 0);
        });
    }
}
