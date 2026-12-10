//! Every HTTP hop, including favicon redirects, goes through the same pinned transport.
mod worker;
use hickory_resolver::{TokioResolver, config::LookupIpStrategy};
use reqwest::{Client, Response, header::LOCATION, redirect::Policy};
use scraper::{Html, Selector};
use std::{
    net::{IpAddr, SocketAddr},
    sync::OnceLock,
};
use tokio::time::{Duration, Instant};
use url::{Host, Url};
pub(super) use worker::LinkMetadataWorker;

const HTML_LIMIT: usize = 512 * 1024;
const ICON_LIMIT: usize = 128 * 1024;

pub(super) trait Network: Send + Sync + 'static {
    fn resolve(&self, host: &str) -> impl Future<Output = Option<Vec<IpAddr>>> + Send;
    fn get(&self, url: Url, peer: SocketAddr) -> impl Future<Output = Option<Response>> + Send;
}

#[derive(Default)]
pub(super) struct PublicNetwork(OnceLock<Option<TokioResolver>>);

impl Network for PublicNetwork {
    async fn resolve(&self, host: &str) -> Option<Vec<IpAddr>> {
        let resolver = self
            .0
            .get_or_init(|| {
                let mut builder = TokioResolver::builder_tokio().ok()?;
                builder.options_mut().ip_strategy = LookupIpStrategy::Ipv4AndIpv6;
                Some(builder.build())
            })
            .as_ref()?;
        Some(
            resolver
                .lookup_ip(format!("{}.", host.trim_end_matches('.')))
                .await
                .ok()?
                .iter()
                .collect(),
        )
    }

    async fn get(&self, url: Url, peer: SocketAddr) -> Option<Response> {
        let client = Client::builder()
            .no_proxy()
            .redirect(Policy::none())
            .resolve(url.host_str()?, peer)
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

async fn peer(net: &impl Network, url: &Url) -> Option<SocketAddr> {
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    let ips = addresses(net, url.host()?).await?;
    ips.iter()
        .copied()
        .all(public_address)
        .then_some(SocketAddr::new(*ips.first()?, url.port_or_known_default()?))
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
    let peer = peer(net, url).await?;
    if Instant::now() >= until {
        return None;
    }
    net.get(url.clone(), peer).await
}

async fn download(
    net: &impl Network,
    mut url: Url,
    limit: usize,
    until: Instant,
) -> Option<(Url, Vec<u8>)> {
    for _ in 0..=5 {
        let response = checked_get(net, &url, until).await?;
        if !response.status().is_redirection() {
            return Some((url, limited_body(response, limit).await?));
        }
        url = url
            .join(response.headers().get(LOCATION)?.to_str().ok()?)
            .ok()?;
    }
    None
}

struct Metadata {
    title: Option<String>,
    icon: Option<Vec<u8>>,
}

fn page(html: &[u8]) -> (Option<String>, String) {
    let doc = Html::parse_document(&String::from_utf8_lossy(html));
    let select = |s| Selector::parse(s).expect("static HTML selector");
    let title = doc
        .select(&select("title"))
        .map(|el| el.text().collect::<String>())
        .chain(
            doc.select(&select("meta[property='og:title']"))
                .filter_map(|el| el.attr("content").map(String::from)),
        )
        .map(|s| crate::capture::preview(s.trim()))
        .find(|s| !s.is_empty());
    let icon = doc
        .select(&select("link[rel][href]"))
        .find(|el| {
            el.attr("rel")
                .unwrap_or_default()
                .split_ascii_whitespace()
                .any(|rel| {
                    rel.eq_ignore_ascii_case("icon") || rel.eq_ignore_ascii_case("apple-touch-icon")
                })
        })
        .and_then(|el| el.attr("href"))
        .unwrap_or("/favicon.ico");
    (title, icon.to_owned())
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

async fn fetch(net: &impl Network, url: Url) -> Option<Metadata> {
    let until = Instant::now() + Duration::from_secs(3);
    let result = tokio::time::timeout_at(until, fetch_until(net, url, until))
        .await
        .ok()?;
    if Instant::now() >= until {
        return None;
    }
    result
}

async fn fetch_until(net: &impl Network, url: Url, until: Instant) -> Option<Metadata> {
    let (final_url, html) = download(net, url, HTML_LIMIT, until).await?;
    let (title, href) = page(&html);
    let icon = match final_url.join(&href) {
        Ok(url) => download(net, url, ICON_LIMIT, until)
            .await
            .map(|(_, bytes)| bytes)
            .filter(|b| valid_icon(b)),
        Err(_) => None,
    };
    (title.is_some() || icon.is_some()).then_some(Metadata { title, icon })
}

#[cfg(test)]
mod tests;
