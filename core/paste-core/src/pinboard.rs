use crate::*;
use rusqlite::{OptionalExtension, Transaction};
use serde::Deserialize;
use std::collections::HashSet;

const BOARDS: &str = "SELECT b.id,b.name,b.color,b.position,
    (SELECT count(*) FROM pinboard_items pi JOIN items i ON i.id=pi.item_id
     WHERE pi.pinboard_id=b.id AND i.deleted_at IS NULL)
    FROM pinboards b";
const ORDER: &str = " ORDER BY b.position,b.created_at,b.id";

fn board(row: &rusqlite::Row<'_>) -> rusqlite::Result<Pinboard> {
    let color: String = row.get(2)?;
    let color = PinboardColor::deserialize(serde_json::Value::String(color)).map_err(|err| {
        rusqlite::Error::FromSqlConversionFailure(2, rusqlite::types::Type::Text, Box::new(err))
    })?;
    Ok(Pinboard {
        id: row.get(0)?,
        name: row.get(1)?,
        color,
        position: row.get(3)?,
        item_count: row.get::<_, i64>(4)? as u64,
    })
}

fn color_name(color: PinboardColor) -> Result<String> {
    match serde_json::to_value(color)? {
        serde_json::Value::String(value) => Ok(value),
        _ => unreachable!("colors serialize as names"),
    }
}

fn validated_name(input: &str) -> Result<&str> {
    let name = input.trim();
    if name.is_empty() || name.chars().count() > 24 {
        return Err(PasteError::InvalidInput(
            "分组名称须为 1 至 24 个字符".into(),
        ));
    }
    Ok(name)
}

fn get_board(db: &Connection, id: &str) -> Result<Pinboard> {
    db.query_row(&format!("{BOARDS} WHERE b.id=?"), [id], board)
        .optional()?
        .ok_or(PasteError::NotFound)
}

fn required(changed: usize) -> Result<()> {
    if changed == 0 {
        Err(PasteError::NotFound)
    } else {
        Ok(())
    }
}

fn insert_membership(tx: &Transaction<'_>, pinboard_id: &str, item_id: &str) -> Result<bool> {
    let exists: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM pinboards WHERE id=?1)
        AND EXISTS(SELECT 1 FROM items WHERE id=?2 AND deleted_at IS NULL)",
        [pinboard_id, item_id],
        |r| r.get(0),
    )?;
    if !exists {
        return Err(PasteError::NotFound);
    }
    Ok(tx.execute(
        "INSERT INTO pinboard_items(pinboard_id,item_id,position,added_at)
        SELECT ?1,?2,coalesce(min(position)-1,0),?3 FROM pinboard_items WHERE pinboard_id=?1
        ON CONFLICT(pinboard_id,item_id) DO NOTHING",
        params![pinboard_id, item_id, now()?],
    )? > 0)
}

impl PasteEngine {
    fn change_pinboards<T>(&self, update: impl FnOnce(&Transaction<'_>) -> Result<T>) -> Result<T> {
        let value = {
            let mut db = self.db()?;
            let tx = db.transaction()?;
            let value = update(&tx)?;
            tx.commit()?;
            value
        };
        self.notify_history();
        Ok(value)
    }

    pub fn list_pinboards(&self) -> Result<Vec<Pinboard>> {
        let db = self.db()?;
        Ok(db
            .prepare_cached(&format!("{BOARDS}{ORDER}"))?
            .query_map([], board)?
            .collect::<rusqlite::Result<_>>()?)
    }

    pub fn create_pinboard(&self, name: &str, color: PinboardColor) -> Result<Pinboard> {
        self.create_pinboard_with_item(name, color, None)
    }

    pub fn create_pinboard_with_item(
        &self,
        name: &str,
        color: PinboardColor,
        item_id: Option<&str>,
    ) -> Result<Pinboard> {
        let name = validated_name(name)?;
        self.change_pinboards(|tx| {
            let id = uuid::Uuid::now_v7().to_string();
            tx.execute(
                "INSERT INTO pinboards(id,name,color,position,created_at,updated_at)
                SELECT ?1,?2,?3,coalesce(max(position)+1,0),?4,?4 FROM pinboards",
                params![id, name, color_name(color)?, now()?],
            )?;
            if let Some(item_id) = item_id {
                insert_membership(tx, &id, item_id)?;
            }
            get_board(tx, &id)
        })
    }

    pub fn update_pinboard(
        &self,
        id: &str,
        name: Option<String>,
        color: Option<PinboardColor>,
    ) -> Result<Pinboard> {
        let name = name.as_deref().map(validated_name).transpose()?;
        self.change_pinboards(|tx| {
            tx.execute("UPDATE pinboards SET name=coalesce(?2,name),color=coalesce(?3,color),updated_at=?4 WHERE id=?1",
                params![id,name,color.map(color_name).transpose()?,now()?])?;
            get_board(tx,id)
        })
    }

    pub fn delete_pinboard_if_empty(&self, id: &str) -> Result<DeletePinboardResult> {
        {
            let mut db = self.db()?;
            let tx = db.transaction()?;
            let board = get_board(&tx, id)?;
            if board.item_count > 0 {
                return Ok(DeletePinboardResult::NotEmpty { board });
            }
            tx.execute("DELETE FROM pinboards WHERE id=?", [id])?;
            tx.commit()?;
        }
        self.notify_history();
        Ok(DeletePinboardResult::Deleted)
    }

    pub fn delete_pinboard(&self, id: &str) -> Result<()> {
        self.change_pinboards(|tx| {
            tx.execute("UPDATE items SET deleted_at=?2 WHERE history_removed_at IS NOT NULL
                AND id IN (SELECT item_id FROM pinboard_items WHERE pinboard_id=?1)
                AND NOT EXISTS (SELECT 1 FROM pinboard_items WHERE item_id=items.id AND pinboard_id<>?1)",
                params![id,now()?])?;
            required(tx.execute("DELETE FROM pinboards WHERE id=?", [id])?)
        })
    }

    pub fn reorder_pinboards(&self, ids: Vec<String>) -> Result<()> {
        self.change_pinboards(|tx| {
            let ordered = tx
                .prepare("SELECT id FROM pinboards b ORDER BY position,created_at,id")?
                .query_map([], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            let mut remaining: HashSet<_> = ordered.iter().collect();
            let mut stmt =
                tx.prepare("UPDATE pinboards SET position=?1,updated_at=?2 WHERE id=?3")?;
            let stamp = now()?;
            for (position, id) in ids
                .iter()
                .chain(&ordered)
                .filter(|id| remaining.remove(*id))
                .enumerate()
            {
                stmt.execute(params![position as i64, stamp, id])?;
            }
            Ok(())
        })
    }

    pub fn pin_item(&self, pinboard_id: &str, item_id: &str) -> Result<bool> {
        self.change_pinboards(|tx| insert_membership(tx, pinboard_id, item_id))
    }

    pub fn unpin_item(&self, pinboard_id: &str, item_id: &str) -> Result<()> {
        self.remove_item_reference(item_id, Some(pinboard_id), false)
    }

    /// A missing board ID means the history reference. When the user saw
    /// another reference, do not turn a failed pin into a permanent deletion.
    pub fn remove_item_reference(
        &self,
        item_id: &str,
        pinboard_id: Option<&str>,
        require_retained: bool,
    ) -> Result<()> {
        self.change_pinboards(|tx| {
            let stamp = now()?;
            if let Some(board) = pinboard_id {
                tx.execute("DELETE FROM pinboard_items WHERE pinboard_id=? AND item_id=?", [board,item_id])?;
            } else {
                required(tx.execute(
                    "UPDATE items SET history_removed_at=? WHERE id=? AND deleted_at IS NULL AND history_removed_at IS NULL",
                    params![stamp,item_id],
                )?)?;
            }
            let orphaned = tx.execute("UPDATE items SET deleted_at=? WHERE id=? AND deleted_at IS NULL AND history_removed_at IS NOT NULL
                AND NOT EXISTS (SELECT 1 FROM pinboard_items WHERE item_id=items.id)",params![stamp,item_id])?;
            if require_retained && orphaned > 0 {
                return Err(PasteError::InvalidInput("移出后卡片将不再保留，已取消操作".into()));
            }
            Ok(())
        })
    }

    pub fn move_pinboard_item(
        &self,
        pinboard_id: &str,
        item_id: &str,
        to_index: u32,
    ) -> Result<()> {
        self.change_pinboards(|tx| {
            let mut ids = tx
                .prepare(
                    "SELECT item_id FROM pinboard_items WHERE pinboard_id=?
                ORDER BY position,added_at DESC,item_id DESC",
                )?
                .query_map([pinboard_id], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            let from = ids
                .iter()
                .position(|id| id == item_id)
                .ok_or(PasteError::NotFound)?;
            let id = ids.remove(from);
            ids.insert((to_index as usize).min(ids.len()), id);
            let mut stmt = tx.prepare(
                "UPDATE pinboard_items SET position=? WHERE pinboard_id=? AND item_id=?",
            )?;
            for (position, id) in ids.iter().enumerate() {
                stmt.execute(params![position as i64, pinboard_id, id])?;
            }
            Ok(())
        })
    }

    pub fn rename_item(&self, id: &str, title: Option<String>) -> Result<CardSummary> {
        let title = title
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.chars().take(120).collect::<String>());
        self.change_pinboards(|tx| {
            required(tx.execute(
                "UPDATE items SET custom_title=? WHERE id=? AND deleted_at IS NULL",
                params![title, id],
            )?)?;
            query::by_id(tx, &self.blobs, id)
        })
    }

    pub fn delete_item_permanently(&self, id: &str) -> Result<()> {
        self.change_pinboards(|tx| {
            tx.execute("DELETE FROM pinboard_items WHERE item_id=?", [id])?;
            required(tx.execute(
                "UPDATE items SET history_removed_at=coalesce(history_removed_at,?1),deleted_at=?1
                WHERE id=?2 AND deleted_at IS NULL",
                params![now()?, id],
            )?)
        })
    }
}
