use super::*;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;

#[derive(Default)]
struct Fixture {
    addresses: Vec<IpAddr>,
    requests: Arc<Mutex<Vec<(Url, SocketAddr)>>>,
    delay: Duration,
    page_gate: Option<Arc<tokio::sync::Notify>>,
    icon_gate: Option<Arc<tokio::sync::Notify>>,
    responses: Mutex<std::collections::VecDeque<http::Response<Vec<u8>>>>,
}
impl Network for Fixture {
    async fn resolve(&self, _: &str) -> Option<Vec<IpAddr>> {
        Some(self.addresses.clone())
    }
    async fn get(&self, url: Url, peer: SocketAddr) -> Option<reqwest::Response> {
        let icon = url.path() == "/favicon.ico";
        self.requests.lock().unwrap().push((url, peer));
        if let Some(gate) = if icon {
            &self.icon_gate
        } else {
            &self.page_gate
        } {
            gate.notified().await;
        }
        tokio::time::sleep(self.delay).await;
        self.responses.lock().unwrap().pop_front().map(Into::into)
    }
}
fn fixture() -> Fixture {
    Fixture {
        addresses: vec!["8.8.4.4".parse().unwrap()],
        ..Default::default()
    }
}
fn response(body: Vec<u8>) -> http::Response<Vec<u8>> {
    http::Response::new(body)
}
fn url() -> Url {
    Url::parse("https://site.example/article").unwrap()
}

#[tokio::test]
async fn refuses_nonpublic_targets_and_mixed_dns_before_http() {
    let mut net = fixture();
    for host in [
        "localhost",
        "a.localhost.",
        "127.1",
        "10.2.1.1",
        "172.31.255.255",
        "192.168.1.1",
        "169.254.2.1",
        "0.0.0.0",
        "224.1.0.2",
        "255.255.255.255",
        "100.127.255.255",
        "198.18.0.1",
        "192.0.2.1",
        "[::]",
        "[::1]",
        "[fd00::5]",
        "[fe80::2]",
        "[ff02::1]",
        "[::ffff:192.168.0.1]",
        "[2001:db8::1]",
        "[2002::1]",
    ] {
        assert!(
            fetch(&net, Url::parse(&format!("http://{host}/")).unwrap())
                .await
                .is_none(),
            "{host}"
        );
    }
    net.addresses.push("127.0.0.1".parse().unwrap());
    assert!(fetch(&net, url()).await.is_none());
    assert!(
        fetch(&net, Url::parse("ftp://site.example/").unwrap())
            .await
            .is_none()
    );
    assert!(net.requests.lock().unwrap().is_empty());
}

#[tokio::test]
async fn checks_redirect_and_stream_limit() {
    let net = fixture();
    net.responses.lock().unwrap().push_back(
        http::Response::builder()
            .status(302)
            .header("location", "http://127.0.0.1/private")
            .body(vec![])
            .unwrap(),
    );
    assert!(fetch(&net, url()).await.is_none());
    assert_eq!(net.requests.lock().unwrap().len(), 1);
    net.responses
        .lock()
        .unwrap()
        .push_back(response(vec![b'x'; 512 * 1024 + 1]));
    assert!(fetch(&net, url()).await.is_none());
    assert_eq!(net.requests.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn parses_final_page_entities_and_rejects_oversize_icon() {
    let net = fixture();
    net.responses.lock().unwrap().extend([
        http::Response::builder().status(301).header("location","/docs/page").body(vec![]).unwrap(),
        response(br#"<meta property="og:title" content="OG"><title> Hello &amp; world </title><link href="icon.png" rel="shortcut icon">"#.to_vec()),
        response(vec![0;128*1024+1])
    ]);
    let result = fetch(&net, url()).await.unwrap();
    assert_eq!(result.title.as_deref(), Some("Hello & world"));
    assert!(result.icon.is_none());
    let requests = net.requests.lock().unwrap();
    assert_eq!(requests[2].0.path(), "/docs/icon.png");
    assert!(
        requests
            .iter()
            .all(|(_, peer)| peer.to_string() == "8.8.4.4:443")
    );
}

use crate::{
    CardMetadata, CardSummary, EngineEventListener, IngestResult, PasteEngine,
    RawClipboardSnapshot, SettingsPatch,
};
use std::sync::mpsc;

struct Events(mpsc::Sender<CardSummary>);
impl EngineEventListener for Events {
    fn on_item_updated(&self, card: CardSummary) {
        self.0.send(card).unwrap();
    }
    fn on_history_changed(&self) {}
}

#[test]
fn disabled_then_bumped_persists_icon_before_update_event() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    let gate = Arc::new(tokio::sync::Notify::new());
    net.icon_gate = Some(gate.clone());
    let mut png = std::io::Cursor::new(Vec::new());
    image::RgbaImage::new(1, 1)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let bytes = png.into_inner();
    net.responses.lock().unwrap().extend([
        response(br#"<meta property="og:title" content="A &amp; B">"#.to_vec()),
        response(bytes.clone()),
    ]);
    let requests = net.requests.clone();
    let (send, events) = mpsc::channel();
    let engine = PasteEngine::open_with_network(
        dir.path(),
        "test".into(),
        Some(Arc::new(Events(send))),
        net,
    )
    .unwrap();
    let enabled = |on| {
        engine
            .update_settings(SettingsPatch {
                link_previews: Some(on),
                ..Default::default()
            })
            .unwrap()
    };
    enabled(false);
    let snapshot = RawClipboardSnapshot {
        text: Some(url().to_string()),
        ..Default::default()
    };
    engine.ingest(snapshot.clone()).unwrap();
    events.recv().unwrap();
    assert!(events.recv_timeout(Duration::from_millis(80)).is_err());
    assert!(requests.lock().unwrap().is_empty());
    enabled(true);
    let IngestResult::Bumped(card) = engine.ingest(snapshot).unwrap() else {
        panic!("expected bump")
    };
    assert_eq!(events.recv().unwrap(), card);
    // A second engine/GC owns the SQLite writer slot while the network finishes.
    // Publishing the CAS file before acquiring that slot would expose it to sweep.
    let hash = blake3::hash(&bytes).to_hex().to_string();
    let blob_path = dir.path().join("blobs").join(&hash[..2]).join(&hash);
    let other = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    other.execute_batch("BEGIN IMMEDIATE").unwrap();
    gate.notify_one();
    let start = std::time::Instant::now();
    while requests.lock().unwrap().len() < 2 && start.elapsed() < Duration::from_secs(1) {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(requests.lock().unwrap().len(), 2);
    assert!(events.recv_timeout(Duration::from_millis(100)).is_err());
    assert!(!blob_path.exists());
    other.execute_batch("COMMIT").unwrap();
    let update = events.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(update.id, card.id);
    assert_eq!(update.updated_at, card.updated_at);
    let CardMetadata::Link {
        title,
        favicon_blob_hash,
        ..
    } = &update.metadata
    else {
        panic!()
    };
    assert_eq!(title.as_deref(), Some("A & B"));
    assert_eq!(favicon_blob_hash.as_ref(), Some(&hash));
    assert_eq!(requests.lock().unwrap()[1].0.path(), "/favicon.ico");
    engine.run_maintenance_gc().unwrap();
    assert_eq!(std::fs::read(blob_path).unwrap(), bytes);
    assert_eq!(
        engine.query_cards(Default::default()).unwrap().items,
        vec![update]
    );
}

#[test]
fn three_second_deadline_includes_icon_and_ingest_does_not_wait() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    net.delay = Duration::from_millis(1700);
    net.responses
        .lock()
        .unwrap()
        .extend([response(b"<title>Slow</title>".to_vec()), response(vec![])]);
    let requests = net.requests.clone();
    let (send, events) = mpsc::channel();
    let engine = PasteEngine::open_with_network(
        dir.path(),
        "test".into(),
        Some(Arc::new(Events(send))),
        net,
    )
    .unwrap();
    let start = std::time::Instant::now();
    engine
        .ingest(RawClipboardSnapshot {
            text: Some(url().to_string()),
            ..Default::default()
        })
        .unwrap();
    events.recv().unwrap();
    assert!(start.elapsed() < Duration::from_millis(500));
    assert!(events.recv_timeout(Duration::from_millis(3700)).is_err());
    assert_eq!(requests.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn enforces_limit_across_chunks_without_content_length() {
    for extra in [0, 1] {
        let chunks = [vec![0u8; HTML_LIMIT / 2], vec![1u8; HTML_LIMIT / 2 + extra]];
        let body = reqwest::Body::wrap_stream(futures_util::stream::iter(
            chunks.map(Ok::<_, std::io::Error>),
        ));
        let response = reqwest::Response::from(http::Response::new(body));
        assert_eq!(response.content_length(), None);
        assert_eq!(
            limited_body(response, HTML_LIMIT).await.map(|b| b.len()),
            (extra == 0).then_some(HTML_LIMIT)
        );
    }
}

#[test]
fn disabling_cancels_the_three_active_jobs_and_discards_the_queue() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    net.delay = Duration::from_millis(500);
    let requests = net.requests.clone();
    let engine = PasteEngine::open_with_network(dir.path(), "test".into(), None, net).unwrap();
    for n in 0..65 {
        engine
            .ingest(RawClipboardSnapshot {
                text: Some(format!("https://site.example/{n}")),
                ..Default::default()
            })
            .unwrap();
    }
    let start = std::time::Instant::now();
    while requests.lock().unwrap().len() < 3 && start.elapsed() < Duration::from_secs(1) {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(requests.lock().unwrap().len(), 3);
    engine
        .update_settings(SettingsPatch {
            link_previews: Some(false),
            ..Default::default()
        })
        .unwrap();
    engine
        .update_settings(SettingsPatch {
            link_previews: Some(true),
            ..Default::default()
        })
        .unwrap();
    std::thread::sleep(Duration::from_millis(600));
    assert_eq!(requests.lock().unwrap().len(), 3);
}

#[tokio::test]
async fn bounds_redirect_chain_and_rechecks_favicon_destination() {
    let net = fixture();
    for _ in 0..6 {
        net.responses.lock().unwrap().push_back(
            http::Response::builder()
                .status(302)
                .header("location", "/next")
                .body(vec![])
                .unwrap(),
        );
    }
    assert!(fetch(&net, url()).await.is_none());
    assert_eq!(net.requests.lock().unwrap().len(), 6);
    net.responses.lock().unwrap().push_back(response(
        br#"<title>X</title><link rel="apple-touch-icon" href="http://[::1]/icon">"#.to_vec(),
    ));
    assert!(fetch(&net, url()).await.unwrap().icon.is_none());
    assert_eq!(net.requests.lock().unwrap().len(), 7);
}

#[test]
fn another_handle_revokes_inflight_redirects_and_favicons() {
    for first in [
        response(b"<title>Public</title>".to_vec()),
        http::Response::builder()
            .status(302)
            .header("location", "/next")
            .body(vec![])
            .unwrap(),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let alias = dir.path().join("alias");
        std::fs::create_dir(&alias).unwrap();
        let mut net = fixture();
        let gate = Arc::new(tokio::sync::Notify::new());
        net.page_gate = Some(gate.clone());
        net.responses.lock().unwrap().push_back(first);
        let requests = net.requests.clone();
        let engine = PasteEngine::open_with_network(dir.path(), "a".into(), None, net).unwrap();
        let other = PasteEngine::open(alias.join(".."), "b", None).unwrap();
        engine
            .ingest(RawClipboardSnapshot {
                text: Some(url().to_string()),
                ..Default::default()
            })
            .unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(1);
        while requests.lock().unwrap().is_empty() && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(requests.lock().unwrap().len(), 1);
        other
            .update_settings(SettingsPatch {
                link_previews: Some(false),
                ..Default::default()
            })
            .unwrap();
        gate.notify_one();
        std::thread::sleep(Duration::from_millis(120));
        assert_eq!(requests.lock().unwrap().len(), 1);
    }
}
