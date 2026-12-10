use crate::{blob::Blobs, *};
use image::{GenericImageView, ImageFormat};
use std::{io::Cursor, path::Path};
use url::Url;

const PASSWORD_MANAGERS: &[&str] = &[
    "com.apple.Passwords",
    "com.apple.keychainaccess",
    "com.1password.1password",
    "com.agilebits.onepassword7",
    "com.agilebits.onepassword4",
    "com.agilebits.onepassword-osx",
    "com.bitwarden.desktop",
    "com.bitwarden.desktop.mas",
    "org.keepassxc.keepassxc",
    "1Password.exe",
    "Bitwarden.exe",
    "KeePassXC.exe",
];

pub(crate) fn ignore(
    s: &RawClipboardSnapshot,
    settings: &Settings,
    paused: bool,
) -> Option<IgnoreReason> {
    if paused {
        return Some(IgnoreReason::Paused);
    }
    if s.concealed || s.transient || s.auto_generated {
        return Some(IgnoreReason::Sensitive);
    }
    if PASSWORD_MANAGERS
        .iter()
        .copied()
        .chain(settings.ignored_apps.iter().map(String::as_str))
        .any(|id| id.eq_ignore_ascii_case(&s.source_app_id))
    {
        return Some(IgnoreReason::IgnoredApp);
    }
    let bytes = s.files.iter().map(String::len).sum::<usize>()
        + s.image.as_ref().map_or(0, Vec::len)
        + s.text.as_ref().map_or(0, String::len)
        + s.rich.as_ref().map_or(0, |r| r.data.len());
    (bytes as u64 > settings.max_item_bytes).then_some(IgnoreReason::TooLarge)
}

pub(crate) enum Content<'a> {
    Files(&'a [String]),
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

fn http_url(text: &str) -> Option<Url> {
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
            return Some(Self::Files(&s.files));
        }
        if let Some(bytes) = s.image.as_deref() {
            return Some(Self::Image(bytes));
        }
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
            Self::Files(paths) => {
                part(b"files");
                for path in *paths {
                    part(path.as_bytes());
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

    pub fn prepare(self, blobs: &Blobs) -> Result<Prepared> {
        match self {
            Self::Files(paths) => Prepared::files(paths),
            Self::Image(bytes) => Prepared::image(bytes, blobs),
            Self::Text(text, rich) => Prepared::with_format(text, rich, blobs),
            Self::Color(text, color) => {
                let hex = color.hex.clone();
                let mut item = Prepared::text(text, CardMetadata::Color { color }, blobs)?;
                item.search.push('\n');
                item.search.push_str(&normalize(&hex));
                Ok(item)
            }
            Self::Link(text, url) => Prepared::text(
                text,
                CardMetadata::Link {
                    domain: preview(url.host_str().unwrap_or_default()),
                    path: preview(url.path()),
                    title: None,
                    favicon_blob_hash: None,
                },
                blobs,
            ),
        }
    }
}

pub(crate) fn normalize(s: &str) -> String {
    s.trim().replace('\0', " ").to_lowercase()
}

pub(crate) fn indexed_body(text: &str) -> String {
    const MAX_BYTES: usize = 32 * 1024;
    let text = text.trim_start();
    let mut body = normalize(&text[..text.floor_char_boundary(MAX_BYTES)]);
    // Lowercasing can expand a character, e.g. İ becomes i plus a combining dot.
    body.truncate(body.floor_char_boundary(MAX_BYTES));
    body
}

pub(crate) fn preview(s: &str) -> String {
    s.chars().take(512).collect()
}

pub(crate) struct Prepared {
    pub kind: ItemKind,
    pub meta: serde_json::Value,
    pub preview: String,
    pub search: String,
    pub byte_size: usize,
    pub inline: Option<String>,
    pub payload: Option<String>,
    pub rich: Option<String>,
    pub thumb: Option<String>,
}
impl Prepared {
    fn new(meta: CardMetadata, display: &str, byte_size: usize) -> Result<Self> {
        Ok(Self {
            kind: meta.kind(),
            meta: serde_json::to_value(meta)?,
            preview: preview(display),
            search: indexed_body(display),
            byte_size,
            inline: None,
            payload: None,
            rich: None,
            thumb: None,
        })
    }
    fn text(text: &str, meta: CardMetadata, blobs: &Blobs) -> Result<Self> {
        let mut item = Self::new(meta, text, text.len())?;
        if text.len() <= 16 * 1024 {
            item.inline = Some(text.into());
        } else {
            item.payload = Some(blobs.put(text.as_bytes())?);
        }
        Ok(item)
    }
    fn with_format(text: &str, rich: Option<&RichPayload>, blobs: &Blobs) -> Result<Self> {
        let meta = CardMetadata::Text {
            characters: text.chars().count(),
            lines: text.lines().count(),
            rich_format: rich.map(|r| r.format),
        };
        let mut item = Prepared::text(text, meta, blobs)?;
        if let Some(r) = rich {
            item.rich = Some(blobs.put(&r.data)?);
            item.byte_size += r.data.len();
        }
        Ok(item)
    }
    fn files(paths: &[String]) -> Result<Self> {
        let names: Vec<_> = paths
            .iter()
            .map(|p| {
                Path::new(p)
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or(p)
            })
            .collect();
        let mut item = Self::new(
            CardMetadata::Files {
                count: paths.len(),
                first_name: preview(names[0]),
            },
            &names.join("\n"),
            paths.iter().map(String::len).sum(),
        )?;
        item.meta["paths"] = serde_json::to_value(paths)?;
        Ok(item)
    }
    fn image(bytes: &[u8], blobs: &Blobs) -> Result<Self> {
        let format = image::guess_format(bytes)?;
        let img = image::load(Cursor::new(bytes), format)?;
        let (width, height) = img.dimensions();
        let meta = CardMetadata::Image {
            width,
            height,
            format: format.extensions_str()[0].into(),
        };
        let mut item = Self::new(meta, &format!("{width} × {height}"), bytes.len())?;
        let thumb = img.thumbnail(width.min(480), height.min(480)).into_rgba8();
        let mut out = Cursor::new(Vec::new());
        thumb.write_to(&mut out, ImageFormat::Png)?;
        item.payload = Some(blobs.put(bytes)?);
        item.thumb = Some(blobs.put(out.get_ref())?);
        Ok(item)
    }
}
