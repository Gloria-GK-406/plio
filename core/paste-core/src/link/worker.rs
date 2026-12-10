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
    sync::{mpsc, oneshot, watch},
    task::JoinSet,
};
use url::Url;

struct Job {
    id: String,
    generation: u64,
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
    stop: Option<oneshot::Sender<()>>,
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
        let (stop, stopped) = oneshot::channel();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        let thread = thread::Builder::new()
            .name("paste-link-preview".into())
            .spawn(move || {
                let state = WorkerState {
                    db,
                    blobs,
                    listener,
                };
                runtime.block_on(async {
                    tokio::select! { biased; _ = stopped => (), _ = state.run(Arc::new(net), pending, changes) => () }
                });
            })?;
        Ok(Self {
            jobs,
            generation,
            stop: Some(stop),
            thread: Some(thread),
        })
    }

    pub(crate) fn epoch(&self) -> u64 {
        *self.generation.borrow()
    }
    pub(crate) fn invalidate(&self) {
        self.generation.send_modify(|g| *g += 1);
    }
    pub(crate) fn submit(&self, result: &IngestResult, generation: u64) {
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
                generation,
            });
        }
    }
}

struct WorkerState {
    db: Arc<Mutex<Connection>>,
    blobs: Blobs,
    listener: Option<Arc<dyn EngineEventListener>>,
}

impl WorkerState {
    async fn run(
        &self,
        net: Arc<impl Network>,
        mut pending: mpsc::Receiver<Job>,
        mut changes: watch::Receiver<u64>,
    ) {
        let mut active = JoinSet::new();
        loop {
            tokio::select! {
                biased;
                change = changes.changed() => {
                    if change.is_err() { break; }
                    active.abort_all();
                }
                Some(done) = active.join_next(), if !active.is_empty() => {
                    if let Ok((job, Some(metadata))) = done {
                        self.finish(job, metadata, &changes);
                    }
                }
                Some(job) = pending.recv(), if active.len() < 3 => {
                    if job.generation != *changes.borrow() { continue; }
                    if let Some(url) = self.pending_url(&job.id) {
                        let net = Arc::clone(&net);
                        let permit = changes.clone();
                        active.spawn(async move {
                            let value = authorized_fetch(net.as_ref(), url, job.generation, &permit).await;
                            (job, value)
                        });
                    }
                }
            }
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
        if job.generation != *changes.borrow() || !storage::settings(&tx)?.link_previews {
            return Ok(None);
        }
        let card = Self::merge(&tx, &self.blobs, &job.id, metadata)?;
        tx.commit()?;
        Ok(Some(card))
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
