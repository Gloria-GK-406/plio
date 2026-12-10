use crate::{blob::Blobs, *};
use rusqlite::Connection;
use std::{fs, path::Path};

struct Stored {
    meta: String,
    inline: Option<String>,
    payload: Option<String>,
    rich: Option<String>,
}
impl Stored {
    fn payload_path(&self, blobs: &Blobs) -> Result<std::path::PathBuf> {
        let hash = self
            .payload
            .as_deref()
            .ok_or_else(|| PasteError::Storage("missing payload hash".into()))?;
        blobs.path(hash)
    }
    fn text_detail(&self, format: Option<RichFormat>, blobs: &Blobs) -> Result<ItemDetail> {
        Ok(ItemDetail::Text {
            text: self.text(blobs)?,
            rich: self.rich_payload(format, blobs)?,
        })
    }
    fn rich_payload(
        &self,
        format: Option<RichFormat>,
        blobs: &Blobs,
    ) -> Result<Option<RichPayload>> {
        let Some((format, hash)) = format.zip(self.rich.as_deref()) else {
            return Ok(None);
        };
        Ok(Some(RichPayload {
            format,
            data: fs::read(blobs.path(hash)?)?,
        }))
    }
    fn text(&self, blobs: &Blobs) -> Result<String> {
        match &self.inline {
            Some(s) => Ok(s.clone()),
            None => Ok(fs::read_to_string(self.payload_path(blobs)?)?),
        }
    }
}

pub(crate) fn load(db: &Connection, blobs: &Blobs, id: &str) -> Result<ItemDetail> {
    let sql = "SELECT meta_json, inline_text, payload_blob_hash, rich_payload_blob_hash
               FROM items WHERE id = ? AND deleted_at IS NULL";
    let (meta, inline, payload, rich) = db.query_row(sql, [id], |row| row.try_into())?;
    let data = Stored {
        meta,
        inline,
        payload,
        rich,
    };
    decode(&data, serde_json::from_str(&data.meta)?, blobs)
}

fn decode(data: &Stored, meta: CardMetadata, blobs: &Blobs) -> Result<ItemDetail> {
    match meta {
        CardMetadata::Text { rich_format, .. } => data.text_detail(rich_format, blobs),
        CardMetadata::Image {
            width,
            height,
            format,
        } => Ok(ItemDetail::Image {
            width,
            height,
            format,
            path: data.payload_path(blobs)?,
        }),
        CardMetadata::Color { color } => Ok(ItemDetail::Color {
            text: data.text(blobs)?,
            color,
        }),
        CardMetadata::Link {
            title,
            favicon_blob_hash,
            ..
        } => link_detail(data, blobs, title, favicon_blob_hash),
        CardMetadata::Files { .. } => file_detail(&data.meta),
    }
}

fn file_detail(json: &str) -> Result<ItemDetail> {
    #[derive(serde::Deserialize)]
    struct Paths {
        paths: Vec<String>,
    }
    let list: Paths = serde_json::from_str(json)?;
    Ok(ItemDetail::Files {
        files: list
            .paths
            .into_iter()
            .map(|path| FileReference {
                exists: Path::new(&path).exists(),
                path,
            })
            .collect(),
    })
}

fn link_detail(
    data: &Stored,
    blobs: &Blobs,
    title: Option<String>,
    favicon_blob_hash: Option<String>,
) -> Result<ItemDetail> {
    let url = data.text(blobs)?;
    let parsed = url::Url::parse(url.trim()).map_err(|e| PasteError::Storage(e.to_string()))?;
    Ok(ItemDetail::Link {
        url,
        path: parsed.path().into(),
        domain: parsed.host_str().unwrap_or_default().into(),
        title,
        favicon_blob_hash,
    })
}
