use crate::*;
mod raster;
use image::GenericImageView;
pub(crate) use raster::Raster;
use std::{borrow::Cow, path::Path};
use url::Url;

pub(crate) fn ignore(
    s: &RawClipboardSnapshot,
    settings: &Settings,
    paused: bool,
) -> Option<IgnoreReason> {
    if paused {
        return Some(IgnoreReason::Paused);
    }
    if settings.ignore_concealed && s.concealed {
        return Some(IgnoreReason::Sensitive);
    }
    if settings.ignore_transient && (s.transient || s.auto_generated) {
        return Some(IgnoreReason::Sensitive);
    }
    if settings
        .ignored_apps
        .iter()
        .any(|id| id.eq_ignore_ascii_case(&s.source_app_id))
    {
        return Some(IgnoreReason::IgnoredApp);
    }
    let bytes = s.files.iter().flatten().map(String::len).sum::<usize>()
        + s.file_images.iter().flatten().map(Vec::len).sum::<usize>()
        + s.image.as_ref().map_or(0, Vec::len)
        + s.text.as_ref().map_or(0, String::len)
        + s.rich.as_ref().map_or(0, |r| r.data.len());
    (bytes as u64 > settings.max_item_bytes).then_some(IgnoreReason::TooLarge)
}

pub(crate) struct FileItem<'a> {
    path: Option<&'a str>,
    image: Option<(&'a [u8], &'static str)>,
}

pub(crate) enum Content<'a> {
    Files(Vec<FileItem<'a>>),
    Image(&'a [u8]),
    Text(&'a str, Option<&'a RichPayload>),
    Link(&'a str, Url),
    Color(&'a str, ColorMetadata),
}

fn color_value(text: &str) -> Option<ColorMetadata> {
    let s = text.trim();
    let function = s.split_once('(').map(|(name, _)| name);
    if !s.starts_with('#')
        && !["rgb", "rgba", "hsl", "hsla"]
            .iter()
            .any(|f| function.is_some_and(|name| name.eq_ignore_ascii_case(f)))
    {
        return None;
    }
    let c = s.parse::<csscolorparser::Color>().ok()?;
    let [h, s, l, _] = c.to_hsla();
    Some(ColorMetadata {
        hex: c.to_css_hex().to_string().to_uppercase(),
        rgba: c.to_rgba8(),
        hsl: [h, s, l],
    })
}

pub(crate) fn http_url(text: &str) -> Option<Url> {
    let s = text.trim();
    let (scheme, _) = s.split_once("://")?;
    if !["http", "https"]
        .iter()
        .any(|x| x.eq_ignore_ascii_case(scheme))
        || s.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return None;
    }
    Url::parse(s).ok().filter(Url::has_host)
}

impl<'a> Content<'a> {
    pub fn select(s: &'a RawClipboardSnapshot) -> Option<Self> {
        if !s.files.is_empty() {
            let paired = s.files.len() == s.file_images.len();
            let files: Vec<_> = s
                .files
                .iter()
                .enumerate()
                .filter_map(|(index, path)| {
                    let path = path.as_deref();
                    let image = paired
                        .then(|| s.file_images[index].as_deref())
                        .flatten()
                        .and_then(|bytes| {
                            let format = Raster::decode(bytes).ok()?.format;
                            Some((bytes, format.extensions_str()[0]))
                        });
                    (path.is_some() || image.is_some()).then_some(FileItem { path, image })
                })
                .collect();
            if !files.is_empty() {
                return Some(Self::Files(files));
            }
        }
        if let Some(bytes) = s.image.as_deref().filter(|b| !b.is_empty()) {
            return Some(Self::Image(bytes));
        }
        Self::from_text(s)
    }
    pub fn from_text(s: &'a RawClipboardSnapshot) -> Option<Self> {
        let text = s.text.as_deref().filter(|s| !s.is_empty())?;
        if let Some(c) = color_value(text) {
            return Some(Self::Color(text, c));
        }
        if let Some(url) = http_url(text) {
            return Some(Self::Link(text, url));
        }
        Some(Self::Text(text, s.rich.as_ref()))
    }

    /// Frame each representation so adjacent paths, and rich/plain payloads, cannot alias.
    pub fn fingerprint(&self) -> blake3::Hash {
        let mut h = blake3::Hasher::new();
        let mut part = |data: &[u8]| {
            h.update(&(data.len() as u64).to_le_bytes());
            h.update(data);
        };
        match self {
            Self::Files(files) => {
                let paired = files.iter().any(|file| file.image.is_some());
                part(if paired { b"files+images" } else { b"files" });
                for file in files {
                    part(file.path.unwrap_or_default().as_bytes());
                    if paired {
                        part(file.image.map_or(&[], |(bytes, _)| bytes));
                    }
                }
            }
            Self::Image(data) => {
                part(b"image");
                part(data);
            }
            Self::Color(text, _) => {
                part(b"color");
                part(text.as_bytes());
            }
            Self::Link(text, _) => {
                part(b"link");
                part(text.as_bytes());
            }
            Self::Text(text, rich) => {
                part(b"text");
                part(text.as_bytes());
                if let Some(r) = rich {
                    part(r.format.tag());
                    part(&r.data);
                }
            }
        }
        h.finalize()
    }

    pub fn prepare_with_fallback(
        self,
        s: &'a RawClipboardSnapshot,
        hash: blake3::Hash,
    ) -> std::result::Result<(blake3::Hash, Prepared<'a>), IgnoreReason> {
        match self.prepare() {
            Ok(item) => Ok((hash, item)),
            Err(IgnoreReason::Unsupported) => {
                let text = Self::from_text(s).ok_or(IgnoreReason::Unsupported)?;
                Ok((text.fingerprint(), text.prepare()?))
            }
            Err(reason) => Err(reason),
        }
    }

    pub(crate) fn prepare(self) -> std::result::Result<Prepared<'a>, IgnoreReason> {
        Ok(match self {
            Self::Files(files) => Prepared::files(&files),
            Self::Image(bytes) => Prepared::image(bytes).map_err(|e| match e {
                image::ImageError::Limits(_) => IgnoreReason::TooLarge,
                _ => IgnoreReason::Unsupported,
            })?,
            Self::Text(text, rich) => Prepared::with_format(text, rich),
            Self::Color(text, color) => {
                let hex = color.hex.clone();
                let mut item = Prepared::text(text, CardMetadata::Color { color });
                item.search.push('\n');
                item.search.push_str(&normalize(&hex));
                item
            }
            Self::Link(text, url) => Prepared::text(
                text,
                CardMetadata::Link {
                    domain: preview(url.host_str().unwrap_or_default()),
                    path: preview(url.path()),
                    title: None,
                    favicon_blob_hash: None,
                },
            ),
        })
    }
}

pub(crate) fn normalize(s: &str) -> String {
    s.trim().replace('\0', " ").to_lowercase()
}

pub(crate) const INDEXED_BODY_BYTES: usize = 32 * 1024;

pub(crate) fn indexed_body(text: &str) -> String {
    let text = text.trim_start();
    let mut body = normalize(&text[..text.floor_char_boundary(INDEXED_BODY_BYTES)]);
    // Lowercasing can expand a character, e.g. İ becomes i plus a combining dot.
    body.truncate(body.floor_char_boundary(INDEXED_BODY_BYTES));
    body
}

pub(crate) fn preview(s: &str) -> String {
    s.chars().take(512).collect()
}

pub(crate) struct Prepared<'a> {
    pub kind: ItemKind,
    pub meta: serde_json::Value,
    pub preview: String,
    pub search: String,
    pub byte_size: usize,
    pub inline: Option<&'a str>,
    pub payload: Option<Cow<'a, [u8]>>,
    pub rich: Option<&'a [u8]>,
    pub thumb: Option<Vec<u8>>,
}
impl<'a> Prepared<'a> {
    pub(crate) fn has_blobs(&self) -> bool {
        self.payload.is_some() || self.rich.is_some() || self.thumb.is_some()
    }

    fn new(meta: CardMetadata, display: &str, byte_size: usize) -> Self {
        Self {
            kind: meta.kind(),
            meta: serde_json::json!(meta),
            preview: preview(display),
            search: indexed_body(display),
            byte_size,
            inline: None,
            payload: None,
            rich: None,
            thumb: None,
        }
    }
    fn text(text: &'a str, meta: CardMetadata) -> Self {
        let mut item = Self::new(meta, text, text.len());
        if text.len() <= 16 * 1024 {
            item.inline = Some(text);
        } else {
            item.payload = Some(Cow::Borrowed(text.as_bytes()));
        }
        item
    }
    fn with_format(text: &'a str, rich: Option<&'a RichPayload>) -> Self {
        let meta = CardMetadata::Text {
            characters: text.chars().count(),
            lines: text.lines().count(),
            rich_format: rich.map(|r| r.format),
        };
        let mut item = Prepared::text(text, meta);
        if let Some(r) = rich {
            item.rich = Some(&r.data);
            item.byte_size += r.data.len();
        }
        item
    }
    fn files(files: &[FileItem<'_>]) -> Self {
        let mut names = Vec::with_capacity(files.len());
        let mut paths = Vec::with_capacity(files.len());
        let mut ranges = Vec::with_capacity(files.len());
        // One immutable payload keeps all original encodings under the card's GC lifetime.
        let mut payload = Vec::new();
        for (index, file) in files.iter().enumerate() {
            paths.push(file.path);
            if let Some(path) = file.path {
                names.push(
                    Path::new(path)
                        .file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or(path)
                        .to_owned(),
                );
            }
            ranges.push(file.image.map(|(bytes, format)| {
                if file.path.is_none() {
                    names.push(format!("Image-{}.{}", index + 1, format));
                }
                let offset = payload.len() as u64;
                payload.extend_from_slice(bytes);
                FileImage {
                    blob_path: Default::default(),
                    offset,
                    length: bytes.len() as u64,
                    format: format.into(),
                }
            }));
        }
        let mut item = Self::new(
            CardMetadata::Files {
                count: files.len(),
                first_name: preview(&names[0]),
            },
            &names.join("\n"),
            paths.iter().flatten().map(|p| p.len()).sum::<usize>() + payload.len(),
        );
        item.meta["paths"] = serde_json::json!(paths);
        if !payload.is_empty() {
            item.meta["file_images"] = serde_json::json!(ranges);
            item.payload = Some(Cow::Owned(payload));
        }
        item
    }
    fn image(bytes: &'a [u8]) -> image::ImageResult<Self> {
        Self::from_image(bytes, Raster::decode(bytes)?)
    }
    pub(crate) fn from_image(bytes: &'a [u8], image: Raster) -> image::ImageResult<Self> {
        let (width, height) = image.pixels.dimensions();
        let meta = CardMetadata::Image {
            width,
            height,
            format: image.format.extensions_str()[0].into(),
        };
        let mut item = Self::new(meta, &format!("{width} × {height}"), bytes.len());
        item.payload = Some(Cow::Borrowed(bytes));
        item.thumb = Some(image.thumbnail()?);
        Ok(item)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use image::ImageFormat;
    use std::{cell::Cell, io::Cursor, sync::mpsc, thread, time::Duration};

    // Only the capturing test thread pauses. Other tests decode normally.
    thread_local! {
        static DECODE_GATE: Cell<Option<(mpsc::Sender<()>, mpsc::Receiver<()>)>> = const { Cell::new(None) };
    }

    pub(super) fn pause_image_decode() {
        if let Some((started, resume)) = DECODE_GATE.take() {
            started.send(()).unwrap();
            resume.recv_timeout(Duration::from_secs(5)).unwrap();
        }
    }

    struct Updates(mpsc::Sender<String>);
    impl EngineEventListener for Updates {
        fn on_item_updated(&self, card: CardSummary, cause: ItemUpdateCause) {
            assert_eq!(cause, ItemUpdateCause::Capture);
            self.0.send(card.id).unwrap();
        }
        fn on_history_changed(&self) {}
    }

    fn clear_during_image_decode(second_handle: bool) {
        let dir = tempfile::tempdir().unwrap();
        let (updated, updates) = mpsc::channel();
        let engine =
            PasteEngine::open(dir.path(), "capture", Some(Arc::new(Updates(updated)))).unwrap();
        let other = second_handle.then(|| {
            // Start the second handle after an earlier clear, at a nonzero generation.
            engine.clear_history().unwrap();
            PasteEngine::open(dir.path(), "clear", None).unwrap()
        });
        let clearer = other.as_ref().unwrap_or(&engine);
        let mut png = Cursor::new(Vec::new());
        image::RgbaImage::new(8, 4)
            .write_to(&mut png, ImageFormat::Png)
            .unwrap();
        let snapshot = RawClipboardSnapshot {
            image: Some(png.into_inner()),
            ..Default::default()
        };

        let result = thread::scope(|scope| {
            let (started, decoding) = mpsc::channel();
            let (resume, blocked) = mpsc::channel();
            let capture = &engine;
            let first = snapshot.clone();
            let task = scope.spawn(move || {
                DECODE_GATE.set(Some((started, blocked)));
                capture.ingest(first).unwrap()
            });
            decoding.recv_timeout(Duration::from_secs(5)).unwrap();
            clearer.clear_history().unwrap();
            clearer
                .update_settings(SettingsPatch {
                    sound_enabled: Some(true),
                    ..Default::default()
                })
                .unwrap();
            resume.send(()).unwrap();
            task.join().unwrap()
        });
        assert_eq!(result, IngestResult::Ignored(IgnoreReason::Empty));
        assert!(
            clearer
                .query_cards(QueryFilter::default())
                .unwrap()
                .items
                .is_empty()
        );
        assert!(matches!(updates.try_recv(), Err(mpsc::TryRecvError::Empty)));
        assert_eq!(
            std::fs::read_dir(dir.path().join("blobs")).unwrap().count(),
            0
        );

        let IngestResult::Inserted(card) = engine.ingest(snapshot).unwrap() else {
            panic!("fresh copy must be inserted")
        };
        assert_eq!(updates.try_recv().unwrap(), card.id);
        assert_eq!(
            clearer.query_cards(QueryFilter::default()).unwrap().items,
            [card]
        );
    }

    #[test]
    fn edit_image_inflight_rotation_cannot_cross_delete_or_pinned_clear() {
        for clear in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let engine = PasteEngine::open(dir.path(), "test", None).unwrap();
            let mut png = Cursor::new(Vec::new());
            image::RgbaImage::new(8, 4)
                .write_to(&mut png, ImageFormat::Png)
                .unwrap();
            let IngestResult::Inserted(card) = engine
                .ingest(RawClipboardSnapshot {
                    image: Some(png.into_inner()),
                    ..Default::default()
                })
                .unwrap()
            else {
                panic!()
            };
            let draft = engine.load_editable(&card.id).unwrap();
            engine
                .create_pinboard_with_item("pin", PinboardColor::Blue, Some(&card.id))
                .unwrap();
            let engine = &engine;
            let version = &draft.version;
            thread::scope(|scope| {
                let (started, decoding) = mpsc::channel();
                let (resume, blocked) = mpsc::channel();
                let task = scope.spawn(move || {
                    DECODE_GATE.set(Some((started, blocked)));
                    engine.rotate_image(version, 1)
                });
                decoding.recv_timeout(Duration::from_secs(5)).unwrap();
                if clear {
                    engine.clear_history().unwrap();
                } else {
                    engine.delete_item_permanently(&card.id).unwrap();
                }
                resume.send(()).unwrap();
                assert!(matches!(
                    task.join().unwrap(),
                    Err(PasteError::EditConflict)
                ));
            });
            assert!(
                engine
                    .query_cards(Default::default())
                    .unwrap()
                    .items
                    .is_empty()
            );
            if clear {
                assert_eq!(engine.load_item_detail(&card.id).unwrap(), draft.detail);
            } else {
                assert!(matches!(
                    engine.load_item_detail(&card.id),
                    Err(PasteError::NotFound)
                ));
            }
        }
    }

    #[test]
    fn clear_cancels_inflight_image_on_same_engine() {
        clear_during_image_decode(false);
    }

    #[test]
    fn clear_cancels_inflight_image_across_engines() {
        clear_during_image_decode(true);
    }

    #[test]
    fn clear_between_blob_publication_and_commit_revokes_the_capture() {
        let dir = tempfile::tempdir().unwrap();
        let engine = PasteEngine::open(dir.path(), "capture", None).unwrap();
        let mut other = crate::storage::open(dir.path()).unwrap();
        let text = "待提交".repeat(4_000);
        let hash = blake3::hash(text.as_bytes()).to_hex().to_string();
        let path = engine.blobs.path(&hash).unwrap();
        // WAL readers can see the old policy until this second writer commits.
        let tx = other.transaction().unwrap();
        crate::storage::clear(&tx).unwrap();
        thread::scope(|scope| {
            let writer = scope.spawn(|| {
                engine.ingest(RawClipboardSnapshot {
                    text: Some(text),
                    ..Default::default()
                })
            });
            let start = std::time::Instant::now();
            while !path.exists() && start.elapsed() < Duration::from_secs(2) {
                thread::sleep(Duration::from_millis(2));
            }
            let published_outside_sqlite = path.exists();
            tx.commit().unwrap();
            assert!(published_outside_sqlite);
            assert_eq!(
                writer.join().unwrap().unwrap(),
                IngestResult::Ignored(IgnoreReason::Empty)
            );
        });
        engine.run_maintenance_gc().unwrap();
        assert!(!path.exists());
        assert!(
            engine
                .query_cards(Default::default())
                .unwrap()
                .items
                .is_empty()
        );
    }

    #[test]
    fn duplicate_legacy_image_bumps_without_decoding_again() {
        let dir = tempfile::tempdir().unwrap();
        let engine = PasteEngine::open(dir.path(), "test", None).unwrap();
        // This image was valid before v2 added a maximum width.
        let mut original = Cursor::new(Vec::new());
        image::RgbaImage::new(16385, 1)
            .write_to(&mut original, ImageFormat::Png)
            .unwrap();
        let snap = RawClipboardSnapshot {
            image: Some(original.into_inner()),
            source_app_name: "New camera".into(),
            ..Default::default()
        };
        assert_eq!(
            engine.ingest(snap.clone()).unwrap(),
            IngestResult::Ignored(IgnoreReason::TooLarge)
        );
        let mut thumbnail = Cursor::new(Vec::new());
        image::RgbaImage::new(480, 1)
            .write_to(&mut thumbnail, ImageFormat::Png)
            .unwrap();
        let hash = Content::select(&snap).unwrap().fingerprint();
        {
            let access = engine.blobs.access().unwrap();
            let bytes = snap.image.as_deref().unwrap();
            let payload = access.put(bytes).unwrap();
            let thumb = access.put(thumbnail.get_ref()).unwrap();
            let mut db = engine.db().unwrap();
            let tx = db.transaction().unwrap();
            tx.execute("INSERT INTO items (id,kind,fingerprint,preview_text,search_text,meta_json,
                payload_blob_hash,thumb_blob_hash,source_app_id,source_app_name,byte_size,created_at,updated_at,origin_device_id)
                VALUES ('legacy','image',?,'16385 × 1','16385 × 1','{\"kind\":\"image\",\"width\":16385,\"height\":1,\"format\":\"png\"}',
                ?,?,'old','Old camera',?,1,1,'device')", params![hash.as_bytes(),payload,thumb,bytes.len() as i64]).unwrap();
            tx.commit().unwrap();
        }
        let IngestResult::Bumped(card) = engine.ingest(snap).unwrap() else {
            panic!("expected a bump of the stored image")
        };
        assert_eq!(card.id, "legacy");
        assert!(card.updated_at > 1);
        assert_eq!(card.source_app_name, "New camera");
    }
}
