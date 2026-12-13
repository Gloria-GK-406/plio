//! Every HTTP hop, including favicon redirects, goes through the same pinned transport.
mod worker;
use hickory_resolver::{TokioResolver, config::LookupIpStrategy};
use reqwest::{
    Client, Response,
    header::{CONTENT_TYPE, LOCATION},
    redirect::Policy,
};
use scraper::{Html, Selector};
use std::{
    net::{IpAddr, SocketAddr},
    sync::{Arc, Mutex},
    time::SystemTime,
};
use tokio::time::{Duration, Instant};
use url::{Host, Url};
pub(super) use worker::{CaptureEpoch, LinkMetadataWorker};

const HTML_LIMIT: usize = 512 * 1024;
const ICON_LIMIT: usize = 128 * 1024;
const COVER_LIMIT: usize = 2 * 1024 * 1024;

pub(super) trait Network: Send + Sync + 'static {
    fn resolve(&self, host: &str) -> impl Future<Output = Option<Vec<IpAddr>>> + Send;
    fn get(
        &self,
        url: Url,
        peers: Vec<SocketAddr>,
    ) -> impl Future<Output = Option<Response>> + Send;
}

struct ResolverCache<T>(Option<(Instant, Option<SystemTime>, T)>);

impl<T> Default for ResolverCache<T> {
    fn default() -> Self {
        Self(None)
    }
}

impl<T: Clone> ResolverCache<T> {
    fn get(
        &mut self,
        now: Instant,
        modified: Option<SystemTime>,
        build: impl FnOnce() -> Option<T>,
    ) -> Option<T> {
        if let Some((created, stamp, value)) = &self.0
            && *stamp == modified
            && now.duration_since(*created) < Duration::from_secs(30)
        {
            return Some(value.clone());
        }
        self.0 = build().map(|value| (now, modified, value));
        self.0.as_ref().map(|(_, _, value)| value.clone())
    }
}

#[derive(Default)]
pub(super) struct PublicNetwork(Arc<Mutex<ResolverCache<TokioResolver>>>);

impl Network for PublicNetwork {
    async fn resolve(&self, host: &str) -> Option<Vec<IpAddr>> {
        let cache = self.0.clone();
        let resolver = tokio::task::spawn_blocking(move || {
            #[cfg(unix)]
            let modified = std::fs::metadata("/etc/resolv.conf")
                .and_then(|m| m.modified())
                .ok();
            #[cfg(not(unix))]
            let modified = None;
            cache.lock().ok()?.get(Instant::now(), modified, || {
                let mut builder = TokioResolver::builder_tokio().ok()?;
                builder.options_mut().ip_strategy = LookupIpStrategy::Ipv4AndIpv6;
                Some(builder.build())
            })
        })
        .await
        .ok()??;
        Some(
            resolver
                .lookup_ip(format!("{}.", host.trim_end_matches('.')))
                .await
                .ok()?
                .iter()
                .collect(),
        )
    }

    async fn get(&self, url: Url, peers: Vec<SocketAddr>) -> Option<Response> {
        let client = Client::builder()
            .no_proxy()
            .redirect(Policy::none())
            .resolve_to_addrs(url.host_str()?, &peers)
            .build()
            .ok()?;
        client.get(url).send().await.ok()
    }
}

fn public_address(address: IpAddr) -> bool {
    match address.to_canonical() {
        IpAddr::V4(v4) => !matches!(
            v4.octets(),
            [0 | 10 | 127 | 224..=255, ..]
                | [100, 64..=127, ..]
                | [169, 254, ..]
                | [172, 16..=31, ..]
                | [192, 168, ..]
                | [192, 0, 0 | 2, ..]
                | [192, 88, 99, ..]
                | [198, 18 | 19, ..]
                | [198, 51, 100, ..]
                | [203, 0, 113, ..]
        ),
        // Global unicast only. Exclude special assignments, documentation and transition tunnels.
        IpAddr::V6(v6) => {
            matches!(v6.segments()[0], 0x2000..=0x3fff)
                && !matches!(
                    v6.segments(),
                    [0x2001, 0..=0x1ff | 0xdb8, ..] | [0x2002, ..] | [0x3fff, 0..=0xfff, ..]
                )
        }
    }
}

async fn peers(net: &impl Network, url: &Url) -> Option<Vec<SocketAddr>> {
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    let ips = addresses(net, url.host()?).await?;
    if ips.is_empty() || !ips.iter().copied().all(public_address) {
        return None;
    }
    let port = url.port_or_known_default()?;
    Some(
        ips.into_iter()
            .map(|ip| SocketAddr::new(ip, port))
            .collect(),
    )
}

async fn addresses(net: &impl Network, host: Host<&str>) -> Option<Vec<IpAddr>> {
    match host {
        Host::Domain(name) => {
            let name = name.trim_end_matches('.');
            if name == "localhost" || name.ends_with(".localhost") {
                return None;
            }
            net.resolve(name).await
        }
        Host::Ipv4(ip) => Some(vec![ip.into()]),
        Host::Ipv6(ip) => Some(vec![ip.into()]),
    }
}

async fn limited_body(mut response: Response, limit: usize) -> Option<Vec<u8>> {
    if !response.status().is_success()
        || response.content_length().is_some_and(|n| n > limit as u64)
    {
        return None;
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if chunk.len() > limit - bytes.len() {
            return None;
        }
        bytes.extend_from_slice(&chunk);
    }
    Some(bytes)
}

async fn checked_get(net: &impl Network, url: &Url, until: Instant) -> Option<Response> {
    if Instant::now() >= until {
        return None;
    }
    let peers = peers(net, url).await?;
    if Instant::now() >= until {
        return None;
    }
    net.get(url.clone(), peers).await
}

#[derive(Clone, Copy)]
enum Resource {
    Page,
    Icon,
    Cover,
}

fn is_html(response: &Response) -> bool {
    let Some(value) = response.headers().get(CONTENT_TYPE) else {
        return true;
    };
    value
        .to_str()
        .ok()
        .and_then(|s| s.split(';').next())
        .is_some_and(|mime| {
            let mime = mime.trim();
            mime.eq_ignore_ascii_case("text/html")
                || mime.eq_ignore_ascii_case("application/xhtml+xml")
        })
}

impl Resource {
    fn limit(self, response: &Response) -> Option<usize> {
        match self {
            Self::Page => is_html(response).then_some(HTML_LIMIT),
            Self::Icon => Some(ICON_LIMIT),
            Self::Cover => Some(COVER_LIMIT),
        }
    }
}

fn redirect_target(url: &Url, response: &Response) -> Option<Url> {
    url.join(response.headers().get(LOCATION)?.to_str().ok()?)
        .ok()
}

async fn download(
    net: &impl Network,
    mut url: Url,
    resource: Resource,
    until: Instant,
) -> Option<(Url, Vec<u8>)> {
    for _ in 0..=5 {
        let response = checked_get(net, &url, until).await?;
        if !response.status().is_redirection() {
            let limit = resource.limit(&response)?;
            return Some((url, limited_body(response, limit).await?));
        }
        url = redirect_target(&url, &response)?;
    }
    None
}

struct Metadata {
    title: Option<String>,
    icon: Option<Vec<u8>>,
    cover: Option<Vec<u8>>,
    no_cover_declared: bool,
}

struct Page {
    title: Option<String>,
    icons: Vec<Url>,
    cover: Option<Url>,
}

fn page(html: &[u8], base: &Url) -> Page {
    let doc = Html::parse_document(&String::from_utf8_lossy(html));
    let select = |s| Selector::parse(s).expect("static HTML selector");
    let title = doc
        .select(&select("head title"))
        .map(|el| el.text().collect::<String>())
        .chain(
            doc.select(&select("meta[property='og:title']"))
                .filter_map(|el| el.attr("content").map(String::from)),
        )
        .map(|s| crate::capture::preview(&s.split_whitespace().collect::<Vec<_>>().join(" ")))
        .find(|s| !s.is_empty());
    let cover = [
        "meta[property='og:image'], meta[property='og:image:url']",
        "meta[name='twitter:image'], meta[property='twitter:image'], meta[name='twitter:image:src']",
    ].into_iter().find_map(|selector| {
        doc.select(&select(selector))
            .filter_map(|el| el.attr("content"))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .filter_map(|s| base.join(s).ok())
            .find(|u| matches!(u.scheme(), "http" | "https"))
    });
    let fallback = base.join("/favicon.ico").expect("HTTP base URL");
    let mut icons = Vec::new();
    for el in doc.select(&select("link[rel][href]")) {
        let is_icon = el
            .attr("rel")
            .unwrap_or_default()
            .split_ascii_whitespace()
            .any(|rel| {
                rel.eq_ignore_ascii_case("icon") || rel.eq_ignore_ascii_case("apple-touch-icon")
            });
        if !is_icon
            || el
                .attr("type")
                .is_some_and(|t| t.trim().eq_ignore_ascii_case("image/svg+xml"))
        {
            continue;
        }
        let Ok(icon) = base.join(el.attr("href").unwrap_or_default()) else {
            continue;
        };
        if !icon.path().to_ascii_lowercase().ends_with(".svg")
            && icon != fallback
            && !icons.contains(&icon)
        {
            icons.push(icon);
            if icons.len() == 3 {
                break;
            }
        }
    }
    icons.push(fallback);
    Page {
        title,
        icons,
        cover,
    }
}

fn valid_icon(bytes: &[u8]) -> bool {
    let mut reader = image::ImageReader::new(std::io::Cursor::new(bytes));
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(1024);
    limits.max_image_height = Some(1024);
    limits.max_alloc = Some(8 * 1024 * 1024);
    reader.limits(limits);
    reader
        .with_guessed_format()
        .ok()
        .and_then(|r| r.decode().ok())
        .is_some()
}

// Runs on the blocking pool, before acquiring a blob lease or a database lock.
fn cover_thumbnail(bytes: &[u8]) -> Option<Vec<u8>> {
    let format = image::guess_format(bytes).ok()?;
    if !matches!(
        format,
        image::ImageFormat::Jpeg
            | image::ImageFormat::Png
            | image::ImageFormat::WebP
            | image::ImageFormat::Gif
    ) {
        return None;
    }
    let mut reader = image::ImageReader::with_format(std::io::Cursor::new(bytes), format);
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(4096);
    limits.max_image_height = Some(4096);
    limits.max_alloc = Some(32 * 1024 * 1024);
    reader.limits(limits);
    let image = reader.decode().ok()?;
    if image.width() < 160 || image.height() < 80 {
        return None;
    }
    let thumb = image
        .thumbnail(640.min(image.width()), 640.min(image.height()))
        .into_rgba8();
    let mut output = std::io::Cursor::new(Vec::new());
    thumb.write_to(&mut output, image::ImageFormat::Png).ok()?;
    Some(output.into_inner())
}

async fn fetch(net: &impl Network, url: Url) -> Option<Metadata> {
    let until = Instant::now() + Duration::from_secs(3);
    let (final_url, html) =
        tokio::time::timeout_at(until, download(net, url, Resource::Page, until))
            .await
            .ok()??;
    let Page {
        title,
        icons,
        cover,
    } = page(&html, &final_url);
    let icon = tokio::time::timeout_at(until, fetch_icon(net, icons, until))
        .await
        .ok()?;
    if Instant::now() >= until {
        return None;
    }
    // A slow optional cover must never discard an already fetched title or favicon.
    let no_cover_declared = cover.is_none();
    let cover = if let Some(url) = cover {
        tokio::time::timeout_at(until, download(net, url, Resource::Cover, until))
            .await
            .ok()
            .flatten()
            .map(|(_, bytes)| bytes)
    } else {
        None
    };
    (title.is_some() || icon.is_some() || cover.is_some()).then_some(Metadata {
        title,
        icon,
        cover,
        no_cover_declared,
    })
}

async fn fetch_icon(net: &impl Network, candidates: Vec<Url>, until: Instant) -> Option<Vec<u8>> {
    for candidate in candidates {
        if let Some((_, bytes)) = download(net, candidate, Resource::Icon, until).await
            && valid_icon(&bytes)
        {
            return Some(bytes);
        }
    }
    None
}

#[cfg(test)]
mod tests;
