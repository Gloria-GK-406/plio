//! Local, platform-independent clipboard history. All timestamps are Unix milliseconds.
mod blob;
mod capture;
mod detail;
mod link;
mod model;
mod query;
mod storage;

pub use model::*;

use blob::Blobs;
use rusqlite::{Connection, params};
use std::{
    path::Path,
    sync::{Arc, Mutex, MutexGuard},
    time::{SystemTime, UNIX_EPOCH},
};

pub struct PasteEngine {
    worker: link::LinkMetadataWorker,
    db: Arc<Mutex<Connection>>,
    blobs: Blobs,
    device_id: String,
    listener: Option<Arc<dyn EngineEventListener>>,
}

impl PasteEngine {
    pub fn open(
        data_dir: impl AsRef<Path>,
        device_id: impl Into<String>,
        event_listener: Option<Arc<dyn EngineEventListener>>,
    ) -> Result<Self> {
        Self::open_with_network(
            data_dir.as_ref(),
            device_id.into(),
            event_listener,
            link::PublicNetwork::default(),
        )
    }
    fn open_with_network(
        dir: &Path,
        device_id: String,
        event_listener: Option<Arc<dyn EngineEventListener>>,
        network: impl link::Network,
    ) -> Result<Self> {
        let blobs = Blobs::open(dir)?;
        let db = Arc::new(Mutex::new(storage::open(dir)?));
        let worker = link::LinkMetadataWorker::start(
            dir,
            db.clone(),
            blobs.clone(),
            event_listener.clone(),
            network,
        )?;
        Ok(Self {
            worker,
            db,
            blobs,
            device_id,
            listener: event_listener,
        })
    }
    fn db(&self) -> Result<MutexGuard<'_, Connection>> {
        self.db
            .lock()
            .map_err(|_| PasteError::Storage("database lock poisoned".into()))
    }
    pub fn ingest(&self, snapshot: RawClipboardSnapshot) -> Result<IngestResult> {
        let (result, epoch) = {
            let mut db = self.db()?;
            let tx = db.transaction()?;
            let settings = storage::settings(&tx)?;
            let result = storage::ingest(
                &tx,
                &self.blobs,
                &self.device_id,
                &snapshot,
                now()?,
                &settings,
            )?;
            let epoch = settings.link_previews.then(|| self.worker.epoch());
            tx.commit()?;
            (result, epoch)
        };
        if let (Some(l), IngestResult::Inserted(card) | IngestResult::Bumped(card)) =
            (&self.listener, &result)
        {
            l.on_item_updated(card.clone());
        }
        if let Some(epoch) = epoch {
            self.worker.submit(&result, epoch);
        }
        Ok(result)
    }
    pub fn query_cards(&self, filter: QueryFilter) -> Result<CardPage> {
        query::page(&*self.db()?, &self.blobs, filter)
    }
    pub fn list_source_apps(&self) -> Result<Vec<SourceAppSummary>> {
        query::apps(&*self.db()?)
    }

    /// Returned paths are owned by the history and may be removed after deletion and GC.
    pub fn load_item_detail(&self, id: &str) -> Result<ItemDetail> {
        self.load_detail_with_probe(id, Path::try_exists)
    }

    fn load_detail_with_probe(
        &self,
        id: &str,
        probe: impl Fn(&Path) -> std::io::Result<bool>,
    ) -> Result<ItemDetail> {
        let snapshot = {
            let mut db = self.db()?;
            let tx = db.transaction()?;
            let snapshot = detail::load(&tx, &self.blobs, id)?;
            tx.commit()?;
            snapshot
        };
        Ok(snapshot.resolve(probe))
    }
    pub fn delete_item(&self, id: &str) -> Result<()> {
        let changed = self.db()?.execute(
            "UPDATE items SET deleted_at=? WHERE id=? AND deleted_at IS NULL",
            params![now()?, id],
        )?;
        if changed == 0 {
            return Err(PasteError::NotFound);
        }
        self.notify_history();
        Ok(())
    }
    pub fn clear_history(&self) -> Result<()> {
        {
            let mut db = self.db()?;
            db.execute("DELETE FROM items", [])?;
            storage::sweep(&mut db, &self.blobs)?;
        }
        self.notify_history();
        Ok(())
    }
    pub fn run_maintenance_gc(&self) -> Result<()> {
        let changed = {
            let mut db = self.db()?;
            let tx = db.transaction()?;
            let changed = storage::expire(&tx, now()?)?;
            tx.commit()?;
            storage::sweep(&mut db, &self.blobs)?;
            changed
        };
        if changed > 0 {
            self.notify_history();
        }
        Ok(())
    }
    fn notify_history(&self) {
        if let Some(l) = &self.listener {
            l.on_history_changed();
        }
    }
    pub fn get_settings(&self) -> Result<Settings> {
        storage::settings(&*self.db()?)
    }
    pub fn update_settings(&self, patch: SettingsPatch) -> Result<Settings> {
        let mut db = self.db()?;
        let tx = db.transaction()?;
        let disable = patch.link_previews == Some(false);
        let settings = patch.apply(storage::settings(&tx)?);
        tx.execute(
            "UPDATE config SET settings=? WHERE id=1",
            [serde_json::to_string(&settings)?],
        )?;
        if disable {
            // Revoke while SQLite still serializes this update against re-enabling and ingest.
            self.worker.invalidate();
        }
        tx.commit()?;
        Ok(settings)
    }

    /// None resumes capture. Some(i64::MAX) pauses until manually resumed.
    pub fn set_capture_paused(&self, until_epoch_ms: Option<i64>) -> Result<()> {
        self.db()?.execute(
            "UPDATE config SET paused_until=? WHERE id=1",
            [until_epoch_ms],
        )?;
        Ok(())
    }
    pub fn is_capture_paused(&self) -> Result<bool> {
        storage::paused(&*self.db()?, now()?)
    }

    /// Replaces fetched link metadata without changing chronological position.
    pub fn update_link_metadata(
        &self,
        id: &str,
        title: Option<String>,
        favicon_blob_hash: Option<String>,
    ) -> Result<()> {
        let card = {
            let mut db = self.db()?;
            let tx = db.transaction()?;
            let card = storage::update_link(&tx, &self.blobs, id, title, favicon_blob_hash)?;
            tx.commit()?;
            card
        };
        if let Some(l) = &self.listener {
            l.on_item_updated(card);
        }
        Ok(())
    }
}
fn now() -> Result<i64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .map_err(|e| PasteError::Storage(e.to_string()))
}
