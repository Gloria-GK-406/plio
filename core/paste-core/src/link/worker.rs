use super::{Metadata, Network, fetch};
use crate::{
    Blobs, CardMetadata, CardSummary, EngineEventListener, IngestResult, ItemDetail, PasteError,
    Result, detail, query, storage,
};
use rusqlite::Connection;
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, LazyLock, Mutex, Weak},
    thread,
};
use tokio::{
    sync::{mpsc, watch},
    task::JoinSet,
};
use url::Url;

pub(crate) struct CaptureEpoch {
    previews: u64,
    clear: i64,
}

impl CaptureEpoch {
    fn permits_write(&self, db: &Connection) -> Result<bool> {
        let clear: i64 = db.query_row(
            "SELECT coalesce(json_extract(settings, '$.clear_generation'),0)
            FROM config WHERE id=1",
            [],
            |row| row.get(0),
        )?;
        Ok(clear == self.clear && storage::settings(db)?.link_previews)
    }
}

struct Job {
    id: String,
    epoch: CaptureEpoch,
}

type Generations = HashMap<PathBuf, Weak<watch::Sender<u64>>>;

fn shared_generation(dir: &Path) -> Result<Arc<watch::Sender<u64>>> {
    static DIRECTORIES: LazyLock<Mutex<Generations>> = LazyLock::new(Mutex::default);
    let path = dir.canonicalize()?;
    let mut registry = DIRECTORIES
        .lock()
        .map_err(|_| PasteError::Storage("preview registry lock poisoned".into()))?;
    registry.retain(|_, channel| channel.strong_count() > 0);
    let entry = registry.entry(path).or_default();
    if let Some(channel) = entry.upgrade() {
        return Ok(channel);
    }
    let channel = Arc::new(watch::channel(0).0);
    *entry = Arc::downgrade(&channel);
    Ok(channel)
}

pub(crate) struct LinkMetadataWorker {
    jobs: mpsc::Sender<Job>,
    generation: Arc<watch::Sender<u64>>,
    stop: Option<watch::Sender<()>>,
    thread: Option<thread::JoinHandle<()>>,
}

impl LinkMetadataWorker {
    pub(crate) fn start(
        dir: &Path,
        db: Arc<Mutex<Connection>>,
        blobs: Blobs,
        listener: Option<Arc<dyn EngineEventListener>>,
        net: impl Network,
    ) -> Result<Self> {
        let (jobs, pending) = mpsc::channel::<Job>(48);
        let generation = shared_generation(dir)?;
        let changes = generation.subscribe();
        let (stop, mut stopped) = watch::channel(());
        let runtime = tokio::runtime::Builder::new_current_thread()
            .max_blocking_threads(3)
            .enable_all()
            .build()?;
        let thread = thread::Builder::new()
            .name("paste-link-preview".into())
            .spawn(move || {
                let state = Arc::new(WorkerState {
                    db,
                    blobs,
                    listener,
                    stopped: stopped.clone(),
                });
                runtime.block_on(async {
                    tokio::select! { biased; _ = stopped.changed() => (), _ = state.run(Arc::new(net), pending, changes) => () }
                });
                // An already running SQLite call cannot be aborted. It owns its resources
                // and rechecks shutdown after acquiring the writer slot.
                runtime.shutdown_background();
            })?;
        Ok(Self {
            jobs,
            generation,
            stop: Some(stop),
            thread: Some(thread),
        })
    }

    pub(crate) fn epoch(&self, clear: i64) -> CaptureEpoch {
        CaptureEpoch {
            previews: *self.generation.borrow(),
            clear,
        }
    }
    pub(crate) fn invalidate(&self) {
        self.generation.send_modify(|g| *g += 1);
    }
    pub(crate) fn submit(&self, result: &IngestResult, epoch: CaptureEpoch) {
        let (IngestResult::Inserted(card) | IngestResult::Bumped(card)) = result else {
            return;
        };
        if let CardMetadata::Link {
            title,
            favicon_blob_hash,
            ..
        } = &card.metadata
            && (title.is_none() || favicon_blob_hash.is_none())
        {
            let _ = self.jobs.try_send(Job {
                id: card.id.clone(),
                epoch,
            });
        }
    }
}

struct WorkerState {
    stopped: watch::Receiver<()>,
    db: Arc<Mutex<Connection>>,
    blobs: Blobs,
    listener: Option<Arc<dyn EngineEventListener>>,
}

impl WorkerState {
    async fn run(
        self: Arc<Self>,
        net: Arc<impl Network>,
        mut pending: mpsc::Receiver<Job>,
        mut changes: watch::Receiver<u64>,
    ) {
        let mut active = JoinSet::new();
        loop {
            tokio::select! {
                _ = active.join_next(), if !active.is_empty() => {}
                job = pending.recv(), if active.len() < 3 => {
                    let Some(job) = job else { break };
                    if job.epoch.previews == *changes.borrow_and_update() {
                        active.spawn(self.clone().process(net.clone(), job, changes.clone()));
                    }
                }
            }
        }
    }

    async fn process(
        self: Arc<Self>,
        net: Arc<impl Network>,
        job: Job,
        mut changes: watch::Receiver<u64>,
    ) {
        let state = self.clone();
        let id = job.id.clone();
        let Ok(Some(url)) = tokio::task::spawn_blocking(move || state.pending_url(&id)).await
        else {
            return;
        };
        let permit = changes.clone();
        let metadata = tokio::select! {
            biased;
            _ = changes.changed() => return,
            value = authorized_fetch(net.as_ref(), url, job.epoch.previews, &permit) => value,
        };
        if let Some(metadata) = metadata {
            let _ = tokio::task::spawn_blocking(move || self.finish(job, metadata, &changes)).await;
        }
    }

    fn pending_url(&self, id: &str) -> Option<Url> {
        let db = self.db.lock().ok()?;
        if !storage::settings(&db).ok()?.link_previews {
            return None;
        }
        let detail::Snapshot::Ready(ItemDetail::Link {
            url,
            title,
            favicon_blob_hash,
            ..
        }) = detail::load(&db, &self.blobs, id).ok()?
        else {
            return None;
        };
        if title.is_some() && favicon_blob_hash.is_some() {
            return None;
        }
        Url::parse(url.trim()).ok()
    }

    fn finish(&self, job: Job, metadata: Metadata, changes: &watch::Receiver<u64>) {
        if let Ok(Some(card)) = self.persist(&job, metadata, changes)
            && let Some(listener) = &self.listener
        {
            listener.on_item_updated(card);
        }
    }

    fn persist(
        &self,
        job: &Job,
        metadata: Metadata,
        changes: &watch::Receiver<u64>,
    ) -> Result<Option<CardSummary>> {
        let mut db = self
            .db
            .lock()
            .map_err(|_| PasteError::Storage("database lock poisoned".into()))?;
        let tx = db.transaction()?;
        if !self.accepts(job, changes) || !job.epoch.permits_write(&tx)? {
            return Ok(None);
        }
        let card = Self::merge(&tx, &self.blobs, &job.id, metadata)?;
        if !self.accepts(job, changes) {
            return Ok(None);
        }
        tx.commit()?;
        Ok(Some(card))
    }

    fn accepts(&self, job: &Job, changes: &watch::Receiver<u64>) -> bool {
        self.stopped.has_changed().is_ok() && job.epoch.previews == *changes.borrow()
    }

    fn merge(
        tx: &rusqlite::Transaction,
        blobs: &Blobs,
        id: &str,
        metadata: Metadata,
    ) -> Result<CardSummary> {
        let card = query::by_id(tx, blobs, id)?;
        let CardMetadata::Link {
            title,
            favicon_blob_hash,
            ..
        } = card.metadata
        else {
            return Err(PasteError::NotFound);
        };
        let icon = match (favicon_blob_hash, metadata.icon) {
            (None, Some(bytes)) => Some(blobs.put(&bytes)?),
            (old, _) => old,
        };
        storage::update_link(tx, blobs, id, title.or(metadata.title), icon)
    }
}

// Disabling previews takes the watch write lock. Once it returns, no HTTP future
// from the previous generation can start a DNS lookup, redirect or icon request.
async fn authorized_fetch(
    net: &impl Network,
    url: Url,
    generation: u64,
    changes: &watch::Receiver<u64>,
) -> Option<Metadata> {
    let mut request = std::pin::pin!(fetch(net, url));
    std::future::poll_fn(|cx| {
        let permit = changes.borrow();
        if *permit != generation {
            return std::task::Poll::Ready(None);
        }
        request.as_mut().poll(cx)
    })
    .await
}

impl Drop for LinkMetadataWorker {
    fn drop(&mut self) {
        self.stop.take();
        if let Some(handle) = self.thread.take()
            && handle.thread().id() != thread::current().id()
        {
            let _ = handle.join();
        }
    }
}
