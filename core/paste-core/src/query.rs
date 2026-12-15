use crate::{blob::Blobs, capture::normalize, *};
use rusqlite::{Connection, Row, params_from_iter, types::Value};

const CARD_FIELDS: &str = "i.id, i.preview_text,
    CASE WHEN i.kind='files' THEN json_remove(i.meta_json,'$.paths','$.file_images') ELSE i.meta_json END,
    i.thumb_blob_hash,i.source_app_id,i.source_app_name,i.byte_size,i.created_at,i.updated_at,i.custom_title,
    i.history_removed_at IS NULL,coalesce(json_extract(i.meta_json,'$.content_revision'),0)";

fn card(row: &Row<'_>, blobs: &Blobs) -> Result<CardSummary> {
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
        custom_title,
        in_history,
        content_revision,
    ): (_, _, String, Option<String>, _, _, i64, _, _, _, _, _) = row.try_into()?;
    let metadata: CardMetadata = serde_json::from_str(&json)?;
    Ok(CardSummary {
        id,
        preview_text,
        kind: metadata.kind(),
        metadata,
        thumbnail_path: thumb.map(|hash| blobs.path(&hash)).transpose()?,
        source_app_id,
        source_app_name,
        byte_size: bytes as u64,
        created_at,
        updated_at,
        content_revision,
        custom_title,
        in_history,
        pinboard_ids: Vec::new(),
    })
}

pub(crate) fn by_id(db: &Connection, blobs: &Blobs, id: &str) -> Result<CardSummary> {
    let mut stmt = db.prepare_cached(&format!(
        "SELECT {CARD_FIELDS} FROM items i WHERE id=? AND deleted_at IS NULL"
    ))?;
    let mut rows = stmt.query([id])?;
    let mut item = card(rows.next()?.ok_or(PasteError::NotFound)?, blobs)?;
    fill_memberships(db, std::slice::from_mut(&mut item))?;
    Ok(item)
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
        sql.push_str("instr(i.search_text,?)>0 OR (i.custom_title IS NOT NULL AND instr(paste_normalize(i.custom_title),?)>0)");
        args.extend([term.clone().into(), term.into()]);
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

fn scoped_select(scope: &QueryScope, args: &mut Vec<Value>, title_only: &str) -> String {
    match scope {
        QueryScope::History => format!(
            "SELECT {CARD_FIELDS}, {title_only} AS title_only FROM items i WHERE i.deleted_at IS NULL AND i.history_removed_at IS NULL"
        ),
        QueryScope::All => format!(
            "SELECT {CARD_FIELDS}, {title_only} AS title_only FROM items i WHERE i.deleted_at IS NULL"
        ),
        QueryScope::Pinboard { id } => {
            args.push(id.clone().into());
            format!("SELECT {CARD_FIELDS},{title_only} AS title_only,pi.position,pi.added_at FROM pinboard_items pi JOIN items i ON i.id=pi.item_id
                WHERE pi.pinboard_id=? AND i.deleted_at IS NULL")
        }
    }
}

fn page_query(f: QueryFilter) -> Result<(String, Vec<Value>)> {
    let term = normalize(f.query.as_deref().unwrap_or_default());
    let mut args = Vec::new();
    // Links contain no whitespace. searchable() appends a newline before
    // the title. Use the indexed URL, which can exceed the preview and can
    // itself be shorter than the original URL.
    let title_only = if term.is_empty() {
        "0"
    } else {
        args.extend([term.clone().into(), term.clone().into()]);
        "CASE WHEN i.kind='link' AND instr(i.search_text, char(10))>0
         AND (i.custom_title IS NULL OR instr(paste_normalize(i.custom_title), ?)=0)
         THEN instr(substr(i.search_text, 1, instr(i.search_text, char(10))-1), ?)=0
         ELSE 0 END"
    };
    let mut sql = scoped_select(&f.scope, &mut args, title_only);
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
    let group = matches!(f.scope, QueryScope::Pinboard { .. });
    cursor_clause(&mut sql, &mut args, group, f.cursor)?;
    sql.push_str(if group {
        " ORDER BY pi.position,pi.added_at DESC,pi.item_id DESC LIMIT ?"
    } else {
        " ORDER BY i.updated_at DESC,i.id DESC LIMIT ?"
    });
    args.push((i64::from(f.limit) + 1).into());
    Ok((sql, args))
}

pub(crate) fn page(db: &Connection, blobs: &Blobs, f: QueryFilter) -> Result<CardPage> {
    let limit = f.limit as usize;
    let group = matches!(f.scope, QueryScope::Pinboard { .. });
    let (sql, args) = page_query(f)?;
    let mut stmt = db.prepare_cached(&sql)?;
    let mut rows = stmt.query(params_from_iter(args))?;
    let mut page = read_page(&mut rows, blobs, group, limit)?;
    fill_memberships(db, &mut page.items)?;
    Ok(page)
}

fn cursor_clause(
    sql: &mut String,
    args: &mut Vec<Value>,
    group: bool,
    cursor: Option<CardCursor>,
) -> Result<()> {
    match (group, cursor) {
        (_, None) => (),
        (false, Some(CardCursor::Recent { updated_at, id })) => {
            sql.push_str(" AND (i.updated_at,i.id)<(?,?)");
            args.extend([updated_at.into(), id.into()]);
        }
        (
            true,
            Some(CardCursor::Pinboard {
                position,
                added_at,
                id,
            }),
        ) => {
            sql.push_str(" AND (pi.position>? OR (pi.position=? AND (pi.added_at,i.id)<(?,?)))");
            args.extend([position.into(), position.into(), added_at.into(), id.into()]);
        }
        _ => {
            return Err(PasteError::InvalidInput(
                "cursor does not match query scope".into(),
            ));
        }
    }
    Ok(())
}

fn page_cursor(group: bool, row: &Row<'_>, item: &CardSummary) -> Result<CardCursor> {
    let id = item.id.clone();
    Ok(if group {
        CardCursor::Pinboard {
            position: row.get("position")?,
            added_at: row.get("added_at")?,
            id,
        }
    } else {
        CardCursor::Recent {
            updated_at: item.updated_at,
            id,
        }
    })
}

fn read_page(
    rows: &mut rusqlite::Rows<'_>,
    blobs: &Blobs,
    group: bool,
    limit: usize,
) -> Result<CardPage> {
    let mut items = Vec::new();
    let mut title_only_hit_ids = Vec::new();
    let mut cursor = None;
    let mut has_more = false;
    while let Some(row) = rows.next()? {
        if items.len() == limit {
            has_more = true;
            break;
        }
        let item = card(row, blobs)?;
        if items.len() + 1 == limit {
            cursor = Some(page_cursor(group, row, &item)?);
        }
        if row.get::<_, bool>("title_only")? {
            title_only_hit_ids.push(item.id.clone());
        }
        items.push(item);
    }
    Ok(CardPage {
        items,
        title_only_hit_ids,
        next_cursor: cursor.filter(|_| has_more),
    })
}

fn fill_memberships(db: &Connection, items: &mut [CardSummary]) -> Result<()> {
    let mut lookup: std::collections::HashMap<_, _> = items
        .iter_mut()
        .map(|card| (card.id.as_str(), &mut card.pinboard_ids))
        .collect();
    let ids = serde_json::to_string(&lookup.keys().collect::<Vec<_>>())?;
    let mut stmt = db.prepare_cached(
        "SELECT pi.item_id,b.id FROM pinboard_items pi
        JOIN pinboards b ON b.id=pi.pinboard_id WHERE pi.item_id IN (SELECT value FROM json_each(?))
        ORDER BY b.position,b.created_at,b.id",
    )?;
    let mut rows = stmt.query([ids])?;
    while let Some(row) = rows.next()? {
        let id: String = row.get(0)?;
        if let Some(groups) = lookup.get_mut(id.as_str()) {
            groups.push(row.get(1)?);
        }
    }
    Ok(())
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
            let (sql, _) = page_query(filter).unwrap();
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
