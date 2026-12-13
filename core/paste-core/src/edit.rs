use crate::{capture::Content, *};
use rusqlite::{OptionalExtension, Transaction};

impl ContentVersion {
    // Updating a title, pasting or receiving metadata does not invalidate a draft.
    // A fresh revision on every edit and tombstone revival also detects A → B → A.
    pub(crate) fn check(&self, db: &Connection) -> Result<String> {
        db.query_row(
            "SELECT kind FROM items,config WHERE items.id=? AND deleted_at IS NULL AND config.id=1
             AND coalesce(json_extract(meta_json,'$.content_revision'),0)=?
             AND coalesce(json_extract(settings,'$.clear_generation'),0)=?",
            params![self.id, self.revision, self.clear_generation],
            |row| row.get(0),
        )
        .optional()?
        .ok_or(PasteError::EditConflict)
    }
}

fn replacement<'a>(
    kind: &str,
    text: &'a str,
    rich: Option<&'a RichPayload>,
) -> Result<Content<'a>> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(PasteError::InvalidInput("empty content".into()));
    }
    match kind {
        "text" => Ok(Content::Text(text, rich)),
        "link" if rich.is_none() => {
            let (_, authority) = trimmed
                .split_once("://")
                .ok_or_else(|| PasteError::InvalidInput("missing scheme".into()))?;
            let url = capture::http_url(trimmed)
                .filter(|_| !authority.starts_with(['/', '\\']))
                .ok_or_else(|| PasteError::InvalidInput("expected HTTP(S) URL".into()))?;
            Ok(Content::Link(trimmed, url))
        }
        _ => Err(PasteError::InvalidInput("unsupported edit".into())),
    }
}

impl PasteEngine {
    pub fn load_editable(&self, id: &str) -> Result<EditableContent> {
        let _access = self.blobs.access()?;
        let stored = detail::load(&*self.db()?, id)?;
        match stored.decode(&self.blobs)? {
            detail::Snapshot::Ready(
                detail @ (ItemDetail::Text { .. } | ItemDetail::Link { .. }),
            ) => Ok(EditableContent {
                version: stored.version,
                detail,
            }),
            _ => Err(PasteError::InvalidInput("unsupported edit".into())),
        }
    }

    fn publish_edit(
        &self,
        version: &ContentVersion,
        item: &capture::Prepared<'_>,
        access: &blob::BlobAccess<'_>,
    ) -> Result<storage::BlobHashes> {
        validate(&*self.db()?, version, item.byte_size)?;
        storage::BlobHashes::publish(access, item)
    }

    fn commit_edit(
        &self,
        version: &ContentVersion,
        hash: &blake3::Hash,
        item: &capture::Prepared<'_>,
    ) -> Result<(CardSummary, Option<link::CaptureEpoch>)> {
        // Keep the CAS lease from the final preflight until the reference commits.
        let access = self.blobs.access()?;
        let hashes = self.publish_edit(version, item, &access)?;
        let mut db = self.db()?;
        let tx = db.transaction()?;
        let settings = validate(&tx, version, item.byte_size)?;
        replace(&tx, version, hash, item, hashes)?;
        let card = query::by_id(&tx, &self.blobs, &version.id)?;
        let epoch = settings
            .link_previews
            .then(|| self.worker.epoch(version.clear_generation));
        tx.commit()?;
        Ok((card, epoch))
    }

    pub fn edit_item(
        &self,
        version: &ContentVersion,
        text: &str,
        rich: Option<&RichPayload>,
    ) -> Result<CardSummary> {
        let kind = version.check(&*self.db()?)?;
        let content = replacement(&kind, text, rich)?;
        let hash = content.fingerprint();
        let item = content
            .prepare()
            .map_err(|_| PasteError::InvalidInput("invalid content".into()))?;
        let (card, epoch) = self.commit_edit(version, &hash, &item)?;
        self.notify_history();
        if let Some(epoch) = epoch {
            self.worker.submit_card(&card, epoch);
        }
        Ok(card)
    }
}

fn validate(db: &Connection, version: &ContentVersion, bytes: usize) -> Result<Settings> {
    version.check(db)?;
    let settings = storage::settings(db)?;
    if bytes as u64 > settings.max_item_bytes {
        return Err(PasteError::ContentTooLarge);
    }
    Ok(settings)
}

fn replace(
    tx: &Transaction<'_>,
    version: &ContentVersion,
    hash: &blake3::Hash,
    item: &capture::Prepared<'_>,
    blobs: storage::BlobHashes,
) -> Result<()> {
    // A tombstone owns no live references. A live duplicate must retain its own title and pins.
    tx.execute(
        "DELETE FROM items WHERE fingerprint=? AND deleted_at IS NOT NULL",
        [hash.as_bytes()],
    )?;
    let duplicate: Option<String> = tx
        .query_row(
            "SELECT id FROM items WHERE fingerprint=?",
            [hash.as_bytes()],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(id) = duplicate {
        return Err(if id == version.id {
            PasteError::InvalidInput("unchanged".into())
        } else {
            PasteError::DuplicateContent
        });
    }
    let stamp = storage::newest_time(tx, &version.id, now()?)?;
    tx.execute(
        "UPDATE items SET fingerprint=?,preview_text=?,search_text=?,
         meta_json=json_set(?,'$.content_revision',?),inline_text=?,payload_blob_hash=?,
         rich_payload_blob_hash=?,thumb_blob_hash=?,byte_size=?,updated_at=? WHERE id=?",
        params![
            hash.as_bytes(),
            item.preview,
            item.search,
            item.meta.to_string(),
            version.revision + 1,
            item.inline,
            blobs.payload,
            blobs.rich,
            blobs.thumb,
            item.byte_size as i64,
            stamp,
            version.id
        ],
    )?;
    Ok(())
}
