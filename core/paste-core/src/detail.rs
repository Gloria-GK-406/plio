use crate::{blob::Blobs, *};
use rusqlite::Connection;
use std::{fs, path::Path};

pub(crate) struct Stored {
    pub(crate) version: ContentVersion,
    pub(crate) cover_checked: bool,
    meta: String,
    inline: Option<String>,
    payload: Option<String>,
    rich: Option<String>,
}
impl Stored {
    /// Resolve immutable blob references only after dropping the SQLite guard.
    pub(crate) fn decode(&self, blobs: &Blobs) -> Result<Snapshot> {
        decode(self, serde_json::from_str(&self.meta)?, blobs)
    }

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

pub(crate) enum Snapshot {
    Ready(ItemDetail),
    Paths(Vec<String>),
}

impl Snapshot {
    pub(crate) fn resolve(
        self,
        probe: impl Fn(&Path) -> std::io::Result<bool>,
    ) -> Result<ItemDetail> {
        match self {
            Self::Ready(item) => Ok(item),
            Self::Paths(paths) => Ok(ItemDetail::Files {
                files: paths
                    .into_iter()
                    .map(|path| {
                        // An unresolvable path only invalidates that entry. A denied
                        // or interrupted read tells us nothing about its existence.
                        let exists = match probe(Path::new(&path)) {
                            Ok(exists) => exists,
                            Err(e) if e.kind() == std::io::ErrorKind::NotADirectory => false,
                            #[cfg(unix)]
                            Err(e) if e.raw_os_error() == Some(libc::ELOOP) => false,
                            Err(e) => return Err(e),
                        };
                        Ok(FileReference { path, exists })
                    })
                    .collect::<std::io::Result<_>>()?,
            }),
        }
    }
}

pub(crate) fn load(db: &Connection, id: &str) -> Result<Stored> {
    let sql = "SELECT meta_json, inline_text, payload_blob_hash, rich_payload_blob_hash,
               coalesce(json_extract(meta_json,'$.content_revision'),0),
               coalesce(json_extract(settings,'$.clear_generation'),0),
               thumb_blob_hash IS NOT NULL OR json_extract(meta_json,'$.no_cover_declared') IS 1
               FROM items,config WHERE items.id = ? AND deleted_at IS NULL AND config.id=1";
    let (meta, inline, payload, rich, revision, clear_generation, cover_checked) =
        db.query_row(sql, [id], |row| row.try_into())?;
    Ok(Stored {
        version: ContentVersion {
            id: id.to_owned(),
            revision,
            clear_generation,
        },
        cover_checked,
        meta,
        inline,
        payload,
        rich,
    })
}

fn decode(data: &Stored, meta: CardMetadata, blobs: &Blobs) -> Result<Snapshot> {
    let ready = match meta {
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
        CardMetadata::Files { .. } => return file_paths(&data.meta),
    }?;
    Ok(Snapshot::Ready(ready))
}

fn file_paths(json: &str) -> Result<Snapshot> {
    #[derive(serde::Deserialize)]
    struct Paths {
        paths: Vec<String>,
    }
    Ok(Snapshot::Paths(serde_json::from_str::<Paths>(json)?.paths))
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::mpsc, thread, time::Duration};

    #[test]
    fn a_denied_probe_is_not_a_missing_file() {
        let paths = Snapshot::Paths(vec!["/restricted/report".into()]);
        let result = paths.resolve(|_| Err(std::io::ErrorKind::PermissionDenied.into()));
        assert!(
            matches!(result, Err(PasteError::Io(error)) if error.kind() == std::io::ErrorKind::PermissionDenied)
        );
    }

    #[test]
    fn slow_file_probe_allows_capture_and_query_on_same_handle() {
        let dir = tempfile::tempdir().unwrap();
        let engine = PasteEngine::open(dir.path(), "test", None).unwrap();
        let IngestResult::Inserted(card) = engine
            .ingest(RawClipboardSnapshot {
                files: vec!["/slow/volume/test".into()],
                ..Default::default()
            })
            .unwrap()
        else {
            panic!("missing files card")
        };
        let engine = &engine;
        thread::scope(|scope| {
            let (started, probing) = mpsc::channel();
            let (release, wait) = mpsc::channel();
            let reader = scope.spawn(|| {
                engine.load_detail_with_probe(&card.id, move |_| {
                    started.send(()).unwrap();
                    wait.recv_timeout(Duration::from_secs(3)).unwrap();
                    Ok(false)
                })
            });
            probing.recv_timeout(Duration::from_secs(1)).unwrap();
            let (captured, result) = mpsc::channel();
            let writer = scope.spawn(move || {
                engine
                    .ingest(RawClipboardSnapshot {
                        text: Some("still responsive".into()),
                        ..Default::default()
                    })
                    .unwrap();
                captured
                    .send(engine.query_cards(Default::default()).unwrap().items.len())
                    .unwrap();
            });
            let count = result.recv_timeout(Duration::from_secs(1));
            release.send(()).unwrap();
            writer.join().unwrap();
            assert_eq!(count.unwrap(), 2);
            assert_eq!(
                reader.join().unwrap().unwrap(),
                ItemDetail::Files {
                    files: vec![FileReference {
                        path: "/slow/volume/test".into(),
                        exists: false
                    }]
                }
            );
        });
    }
}
