use crate::{blob::Blobs, *};
use rusqlite::{Connection, OptionalExtension};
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
    pub(crate) fn omit_rich(&mut self) {
        self.rich = None;
    }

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
    Paths(Vec<FileReference>),
}

impl Snapshot {
    pub(crate) fn resolve(
        self,
        probe: impl Fn(&Path) -> std::io::Result<bool>,
    ) -> Result<ItemDetail> {
        match self {
            Self::Ready(item) => Ok(item),
            Self::Paths(mut files) => {
                for file in &mut files {
                    let Some(path) = &file.path else { continue };
                    // An unresolvable path only invalidates that entry. A denied
                    // or interrupted read tells us nothing about its existence.
                    file.exists = match probe(Path::new(path)) {
                        Err(e)
                            if file.image.is_some()
                                && e.kind() == std::io::ErrorKind::PermissionDenied =>
                        {
                            false
                        }
                        Ok(exists) => exists,
                        Err(e) if e.kind() == std::io::ErrorKind::NotADirectory => false,
                        #[cfg(unix)]
                        Err(e) if e.raw_os_error() == Some(libc::ELOOP) => false,
                        Err(e) => return Err(e.into()),
                    };
                }
                Ok(ItemDetail::Files { files })
            }
        }
    }
}

// This lookup must be self-contained. A miss is resolved from scratch under
// the blob guard so that a concurrent sweep cannot invalidate a pending read.
pub(crate) fn inline_text(db: &Connection, id: &str, include_rich: bool) -> Result<Option<String>> {
    let sql = "SELECT inline_text FROM items
               WHERE id = ? AND deleted_at IS NULL AND kind = 'text'
               AND inline_text IS NOT NULL AND (NOT ? OR rich_payload_blob_hash IS NULL)";
    Ok(db
        .prepare_cached(sql)?
        .query_row(params![id, include_rich], |row| row.get(0))
        .optional()?)
}

pub(crate) fn load(db: &Connection, id: &str) -> Result<Stored> {
    let sql = "SELECT meta_json, inline_text, payload_blob_hash, rich_payload_blob_hash,
               coalesce(json_extract(meta_json,'$.content_revision'),0),
               coalesce(json_extract(settings,'$.clear_generation'),0),
               thumb_blob_hash IS NOT NULL OR json_extract(meta_json,'$.no_cover_declared') IS 1
               FROM items,config WHERE items.id = ? AND deleted_at IS NULL AND config.id=1";
    let (meta, inline, payload, rich, revision, clear_generation, cover_checked) = db
        .prepare_cached(sql)?
        .query_row([id], |row| row.try_into())?;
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
        CardMetadata::Files { .. } => return file_paths(data, blobs),
    }?;
    Ok(Snapshot::Ready(ready))
}

fn file_paths(data: &Stored, blobs: &Blobs) -> Result<Snapshot> {
    #[derive(serde::Deserialize)]
    struct Paths {
        paths: Vec<Option<String>>,
        #[serde(default)]
        file_images: Vec<Option<FileImage>>,
    }
    let Paths { paths, file_images } = serde_json::from_str(&data.meta)?;
    let mut images = file_images.into_iter();
    let mut files = Vec::with_capacity(paths.len());
    for path in paths {
        let mut image = images.next().flatten();
        if let Some(image) = &mut image {
            image.blob_path = data.payload_path(blobs)?;
        }
        files.push(FileReference {
            path,
            exists: false,
            image,
        });
    }
    Ok(Snapshot::Paths(files))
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
        let paths = Snapshot::Paths(vec![FileReference {
            path: Some("/restricted/report".into()),
            exists: false,
            image: None,
        }]);
        let result = paths.resolve(|_| Err(std::io::ErrorKind::PermissionDenied.into()));
        assert!(
            matches!(result, Err(PasteError::Io(error)) if error.kind() == std::io::ErrorKind::PermissionDenied)
        );
    }

    #[test]
    fn inline_lookup_preserves_text_and_only_skips_unneeded_blobs() {
        let dir = tempfile::tempdir().unwrap();
        let engine = PasteEngine::open(dir.path(), "test", None).unwrap();
        let insert = |text: &str, rich| {
            let IngestResult::Inserted(card) = engine
                .ingest(RawClipboardSnapshot {
                    text: Some(text.into()),
                    rich,
                    ..Default::default()
                })
                .unwrap()
            else {
                panic!("missing card")
            };
            card.id
        };
        let text = "  中文\r\n📋\t正文  ";
        let plain = insert(text, None);
        let html = RichPayload {
            format: RichFormat::Html,
            data: b"<b>formatted</b>".to_vec(),
        };
        let formatted = insert("formatted", Some(html.clone()));
        let color = insert("#697BF5", None);
        {
            let db = engine.db().unwrap();
            assert_eq!(
                inline_text(&db, &plain, true).unwrap().as_deref(),
                Some(text)
            );
            assert_eq!(inline_text(&db, &formatted, true).unwrap(), None);
            assert_eq!(
                inline_text(&db, &formatted, false).unwrap().as_deref(),
                Some("formatted")
            );
            assert_eq!(inline_text(&db, &color, false).unwrap(), None);
        }
        assert_eq!(
            engine.load_item_detail(&formatted).unwrap(),
            ItemDetail::Text {
                text: "formatted".into(),
                rich: Some(html),
            }
        );
        engine.delete_item(&plain).unwrap();
        assert!(engine.load_item_detail(&plain).is_err());
    }

    #[test]
    fn unformatted_detail_reads_the_full_text_without_opening_the_rich_blob() {
        let dir = tempfile::tempdir().unwrap();
        let engine = PasteEngine::open(dir.path(), "test", None).unwrap();
        let text = "正文 📋".repeat(4096);
        let IngestResult::Inserted(card) = engine
            .ingest(RawClipboardSnapshot {
                text: Some(text.clone()),
                rich: Some(RichPayload {
                    format: RichFormat::Html,
                    data: b"<b>example</b>".to_vec(),
                }),
                ..Default::default()
            })
            .unwrap()
        else {
            panic!("missing text card")
        };
        let stored = load(&engine.db().unwrap(), &card.id).unwrap();
        let path = engine.blobs.path(stored.rich.as_deref().unwrap()).unwrap();
        fs::remove_file(path).unwrap();
        assert!(engine.load_item_detail(&card.id).is_err());
        assert_eq!(
            engine.load_item_detail_without_rich(&card.id).unwrap(),
            ItemDetail::Text { text, rich: None }
        );
    }

    #[test]
    fn slow_file_probe_allows_capture_and_query_on_same_handle() {
        let dir = tempfile::tempdir().unwrap();
        let engine = PasteEngine::open(dir.path(), "test", None).unwrap();
        let IngestResult::Inserted(card) = engine
            .ingest(RawClipboardSnapshot {
                files: vec![Some("/slow/volume/test".into())],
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
                engine.load_detail_with_probe(&card.id, true, move |_| {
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
                        path: Some("/slow/volume/test".into()),
                        image: None,
                        exists: false
                    }]
                }
            );
        });
    }
}
