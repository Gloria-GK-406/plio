use crate::{PasteEngine, Result, capture, now, storage};
use rusqlite::{OptionalExtension, Transaction, TransactionBehavior, named_params};
use std::{collections::HashSet, fmt::Write};

const RETRY_DELAY_MS: i64 = 5_000;

// Up to three nonzero 21-bit digits fit into u64. Lengths are disjoint, punctuation
// and spaces are literal, and hex prevents FTS from interpreting operators.
fn gram(chars: &[char]) -> u64 {
    chars.iter().fold(0, |n, &ch| (n << 21) | (ch as u64 + 1))
}

fn encode(grams: impl Iterator<Item = u64>) -> String {
    let mut terms = String::new();
    for value in grams {
        write!(terms, "{value:x} ").expect("writing to a String");
    }
    terms
}

fn tokens(normalized: &str) -> String {
    let chars: Vec<_> = normalized.chars().collect();
    // Short queries only test membership. Store each distinct short gram once, then
    // keep every overlapping trigram in order for exact FTS phrase matching.
    let short: HashSet<_> = chars.windows(1).chain(chars.windows(2)).map(gram).collect();
    encode(short.into_iter().chain(chars.windows(3).map(gram)))
}

pub(crate) fn phrase(term: &str) -> String {
    let chars: Vec<_> = term.chars().collect();
    let terms = encode(chars.windows(chars.len().clamp(1, 3)).map(gram));
    format!("\"{terms}\"")
}

const INSERT: &str = "INSERT INTO image_text_fts(rowid, terms) VALUES (?,?)";

pub(crate) fn migrate_v4(tx: &Transaction<'_>) -> Result<()> {
    let mut read = tx.prepare(
        "SELECT seq, substr(search_text,length(preview_text)+2) FROM items
         WHERE kind='image' AND image_text_state='indexed' AND deleted_at IS NULL",
    )?;
    let mut insert = tx.prepare(INSERT)?;
    let rows = read.query_map([], |row| <(i64, String)>::try_from(row))?;
    for row in rows {
        let (seq, body) = row?;
        insert.execute((seq, tokens(&body)))?;
    }
    tx.execute("UPDATE items SET search_text=preview_text WHERE kind='image' AND image_text_state='indexed'", [])?;
    Ok(())
}

#[derive(Debug, Clone)]
pub struct ImageTextJob {
    pub id: String,
    pub blob_hash: String,
    pub item_generation: i64,
    pub clear_generation: i64,
    pub settings_generation: i64,
    pub retry: bool,
}

impl ImageTextJob {
    fn from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<Self> {
        Ok(ImageTextJob {
            id: row.get(0)?,
            blob_hash: row.get(1)?,
            item_generation: row.get(2)?,
            clear_generation: row.get(3)?,
            settings_generation: row.get(4)?,
            retry: row.get(5)?,
        })
    }

    fn update_if_current(
        &self,
        tx: &Transaction<'_>,
        state: &str,
        now: i64,
    ) -> Result<Option<i64>> {
        let Some(cutoff) = cutoff(tx, now)? else {
            return Ok(None);
        };
        let sql = "UPDATE items SET image_text_state=:state,
            image_text_retry_at=CASE WHEN :state='retry' THEN :retry_at ELSE 0 END
            WHERE id=:id AND kind='image' AND deleted_at IS NULL AND (updated_at>:cutoff OR EXISTS(SELECT 1 FROM pinboard_items WHERE item_id=items.id))
            AND coalesce(payload_blob_hash, '')=:hash AND image_generation=:item AND image_text_state IS :expected
            AND EXISTS (SELECT 1 FROM config WHERE id=1
                AND coalesce(json_extract(settings, '$.clear_generation'), 0)=:clear
                AND coalesce(json_extract(settings, '$.image_text_generation'), 0)=:epoch)
            RETURNING seq";
        let updated = tx
            .query_row(
                sql,
                named_params! {
                    ":state": state,
                    ":retry_at": now + RETRY_DELAY_MS,
                    ":id": self.id,
                    ":cutoff": cutoff,
                    ":hash": self.blob_hash,
                    ":item": self.item_generation,
                    ":expected": self.retry.then_some("retry"),
                    ":clear": self.clear_generation,
                    ":epoch": self.settings_generation,
                },
                |row| row.get(0),
            )
            .optional()?;
        Ok(updated)
    }

    fn result_state(&self, text: Option<&str>) -> &'static str {
        match text {
            Some("") => "empty",
            Some(_) => "indexed",
            None if self.retry => "failed",
            None => "retry",
        }
    }
}

pub(crate) fn reset_index(tx: &Transaction<'_>) -> Result<()> {
    tx.execute(
        "UPDATE config SET settings=json_set(settings, '$.image_text_generation',
        coalesce(json_extract(settings, '$.image_text_generation'), 0)+1) WHERE id=1",
        [],
    )?;
    tx.execute(
        "INSERT INTO image_text_fts(image_text_fts) VALUES('delete-all')",
        [],
    )?;
    tx.execute(
        "UPDATE items SET image_text_state=NULL, image_text_retry_at=0
        WHERE kind='image' AND image_text_state IS NOT NULL",
        [],
    )?;
    index_changed(tx)
}

fn index_changed(tx: &Transaction<'_>) -> Result<()> {
    tx.execute(
        "UPDATE config SET image_text_revision=image_text_revision+1 WHERE id=1",
        [],
    )?;
    Ok(())
}

fn cutoff(tx: &Transaction<'_>, now: i64) -> Result<Option<i64>> {
    let state = storage::monitor_state(tx, now)?;
    Ok(
        (state.settings.image_text_search && !state.paused).then(|| {
            state
                .settings
                .retention_policy
                .millis()
                .map_or(i64::MIN, |ttl| now - ttl)
        }),
    )
}

pub(crate) const NEXT_JOB_SQL: &str = "SELECT i.id, coalesce(payload_blob_hash, ''), image_generation,
            coalesce(json_extract(settings, '$.clear_generation'), 0),
            coalesce(json_extract(settings, '$.image_text_generation'), 0), image_text_state IS 'retry'
            FROM items i JOIN config ON config.id=1
            WHERE i.seq=coalesce(
                (SELECT seq FROM items INDEXED BY image_text_pending
                 WHERE kind='image' AND deleted_at IS NULL AND image_text_state IS NULL AND (updated_at>?1 OR EXISTS(SELECT 1 FROM pinboard_items WHERE item_id=items.id))
                 ORDER BY updated_at DESC, id DESC LIMIT 1),
                (SELECT seq FROM items INDEXED BY image_text_retries
                 WHERE kind='image' AND deleted_at IS NULL AND image_text_state='retry'
                    AND (updated_at>?1 OR EXISTS(SELECT 1 FROM pinboard_items WHERE item_id=items.id)) AND image_text_retry_at<=?2
                 ORDER BY image_text_retry_at, updated_at DESC, id DESC LIMIT 1)
            )";

impl PasteEngine {
    /// Peeks at the newest eligible image. Leaving it pending makes interruption recoverable.
    pub fn next_image_text_job(&self) -> Result<Option<ImageTextJob>> {
        let mut db = self.db()?;
        let tx = db.transaction_with_behavior(TransactionBehavior::Deferred)?;
        let now = now()?;
        let Some(cutoff) = cutoff(&tx, now)? else {
            return Ok(None);
        };
        let job = tx
            .query_row(NEXT_JOB_SQL, [cutoff, now], ImageTextJob::from_row)
            .optional()?;
        tx.commit()?;
        Ok(job)
    }

    /// None reports a recognition failure, an empty string a successful scan with no text.
    /// Returns true only when the visible search index gained text.
    pub fn finish_image_text(&self, job: &ImageTextJob, text: Option<&str>) -> Result<bool> {
        let body = text.map(|value| tokens(&capture::indexed_body(value)));
        let state = job.result_state(body.as_deref());
        let mut db = self.db()?;
        let tx = db.transaction()?;
        let updated = job.update_if_current(&tx, state, now()?)?;
        let indexed = updated.filter(|_| state == "indexed");
        if let Some(seq) = indexed {
            tx.execute(INSERT, (seq, body))?;
            index_changed(&tx)?;
        }
        tx.commit()?;
        Ok(indexed.is_some())
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn queries_remain_compatible_with_version_six_tokens() {
        // Persisted terms must remain readable even when both encoder and query change.
        assert_eq!(super::phrase("a"), "\"62 \"");
        assert_eq!(
            super::phrase("审批记录"),
            "\"16e880c4f408bb1 189e81176205f56 \""
        );
    }
}
