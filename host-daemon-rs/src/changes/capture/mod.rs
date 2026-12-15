mod git;
pub(crate) mod hook;
mod store;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use crate::tasks::owned_tasks::OwnedTasks;
use indexmap::IndexMap;
use serde_json::{Value, json};
use tokio::sync::Semaphore;
use tokio::task::JoinHandle;
use tracing::warn;

use super::BUDGETS;
use crate::gateway::Gateway;
use crate::turns::TurnKey;
use git::Baseline;

const MAX_ACTIVE: usize = 64;
const MAX_REVISIONS: usize = 32;
const MAX_FILES: usize = 128;

fn oid(id: &str) -> bool {
    matches!(id.len(), 40 | 64) && id.bytes().all(|c| c.is_ascii_hexdigit())
}

struct Revision {
    common: PathBuf,
    head: String,
    before: Option<String>,
}

#[derive(Default)]
struct Batch {
    covered: HashMap<PathBuf, Option<blake3::Hash>>,
    changes: Vec<Value>,
    bytes: usize,
    incomplete: bool,
}

fn fingerprint(change: &Value) -> Option<blake3::Hash> {
    let kind = change["kind"]["type"].as_str()?;
    let diff = change["diff"].as_str()?;
    let mut digest = blake3::Hasher::new();
    digest.update(kind.as_bytes());
    if kind == "update" {
        for line in diff.lines().filter(|line| line.starts_with(['+', '-'])) {
            digest.update(line.as_bytes());
            digest.update(b"\n");
        }
    } else {
        digest.update(diff.as_bytes());
    }
    Some(digest.finalize())
}

impl Batch {
    fn push(&mut self, mut change: Value) {
        if let Some(path) = change["path"].as_str()
            && let Some(previous) = self.covered.get(Path::new(path))
        {
            if previous.is_none() || *previous == fingerprint(&change) {
                return;
            }
            change["rcOrigin"] = json!(if change["rcOrigin"] == "commit" {
                "commitNet"
            } else {
                "observedNet"
            });
        }
        if self.changes.len() >= MAX_FILES {
            self.incomplete = true;
            return;
        }
        if change["diff"]
            .as_str()
            .is_some_and(|s| s.len() > BUDGETS.file_patch_bytes)
        {
            change["diff"] = Value::Null;
            self.incomplete = true;
        }
        let bytes = change.to_string().len();
        if self.bytes + bytes > BUDGETS.hunk_bytes {
            self.incomplete = true;
            return;
        }
        self.bytes += bytes;
        self.changes.push(change);
    }
}

#[derive(Default)]
struct Active {
    baseline: Option<JoinHandle<anyhow::Result<Option<Baseline>>>>,
    commands: HashSet<String>,
    ran: bool,
    revisions: Vec<(PathBuf, Revision)>,
    batch: Batch,
}

impl Active {
    fn item(&mut self, item: &Value, started: bool) {
        if item["type"] == "commandExecution" && item["status"] != "declined" {
            self.ran = true;
            if let Some(id) = item["id"].as_str() {
                if started && self.commands.len() < MAX_ACTIVE {
                    self.commands.insert(id.to_owned());
                }
                if !started {
                    self.commands.remove(id);
                }
            }
        }
        let changes = if item["type"] == "fileChange" && item["status"] == "completed" {
            &item["changes"]
        } else {
            &item["rcBashEdits"]["changes"]
        };
        for change in changes.as_array().into_iter().flatten() {
            for name in [
                &change["path"],
                &change["kind"]["movePath"],
                &change["kind"]["move_path"],
            ] {
                if let Some(path) = name.as_str() {
                    if self.batch.covered.len() >= 2048 {
                        self.batch.incomplete = true;
                        return;
                    }
                    self.batch
                        .covered
                        .insert(PathBuf::from(path), fingerprint(change));
                }
            }
        }
    }

    async fn reconcile(&mut self) {
        let mut bases = HashMap::new();
        if let Some(task) = self.baseline.take() {
            match task.await {
                Ok(Ok(Some(base))) => {
                    bases.insert(base.root.clone(), base);
                }
                Ok(Ok(None)) => {}
                _ => self.batch.incomplete = true,
            }
        }
        for (root, revision) in &self.revisions {
            if revision.before.is_some()
                && let Err(error) = revision.capture(root, &mut self.batch).await
            {
                tracing::debug!(%error,"commit changes unavailable");
                self.batch.incomplete = true;
            }
            if let Some(base) = bases.get_mut(root) {
                if revision.before.is_some() {
                    base.advance(revision, &mut self.batch);
                }
            } else if revision.before.is_none() {
                bases.insert(
                    root.clone(),
                    Baseline::clean(root.clone(), revision.head.clone()),
                );
            }
        }
        for base in bases.into_values() {
            if let Err(error) = base.finish(&mut self.batch).await {
                tracing::debug!(%error,"checkout changes unavailable");
                self.batch.incomplete = true;
            }
        }
    }
}

pub(crate) struct Capture {
    active: Mutex<HashMap<TurnKey, Active>>,
    directories: Mutex<IndexMap<String, String>>,
    starts: Arc<Semaphore>,
    slots: Arc<Semaphore>,
    pending: Arc<Semaphore>,
    pub(crate) store: store::Store,
}

impl Capture {
    pub(crate) fn new(directory: Option<&Path>) -> Self {
        Self {
            active: Mutex::default(),
            directories: Mutex::default(),
            starts: Arc::new(Semaphore::new(4)),
            slots: Arc::new(Semaphore::new(4)),
            pending: Arc::new(Semaphore::new(MAX_ACTIVE)),
            store: store::Store::new(directory),
        }
    }

    pub(crate) fn observe_header(&self, header: &Value) {
        if let (Some(thread), Some(directory)) = (header["id"].as_str(), header["cwd"].as_str())
            && Path::new(directory).is_absolute()
        {
            let mut recent = self.directories.lock().expect("shell directories");
            recent.shift_remove(thread);
            recent.insert(thread.to_owned(), directory.to_owned());
            if recent.len() > 256 {
                recent.shift_remove_index(0);
            }
        }
    }

    pub(crate) fn start(&self, key: TurnKey, cwd: Option<String>) {
        let mut map = self.active.lock().expect("shell capture");
        if map.contains_key(&key) {
            return;
        }
        map.retain(|other, _| other.thread_id() != key.thread_id());
        if map.len() >= MAX_ACTIVE {
            warn!("shell edit turn limit reached");
            return;
        }
        let mut active = Active::default();
        let cwd = cwd.or_else(|| {
            self.directories
                .lock()
                .expect("shell directories")
                .get(key.thread_id())
                .cloned()
        });
        if let Ok(pending) = self.pending.clone().try_acquire_owned() {
            let slots = self.starts.clone();
            active.baseline = Some(tokio::spawn(async move {
                let _pending = pending;
                tokio::time::timeout(Duration::from_secs(2), async {
                    let directory = cwd.ok_or_else(|| anyhow::anyhow!("unknown turn directory"))?;
                    anyhow::ensure!(
                        Path::new(&directory).is_absolute(),
                        "nonabsolute turn directory"
                    );
                    let _permit = slots.acquire_owned().await?;
                    Baseline::start(Path::new(&directory)).await
                })
                .await?
            }));
        } else {
            active.batch.incomplete = true;
        }
        map.insert(key, active);
    }

    pub(crate) fn record(&self, key: &TurnKey, item: &Value, started: bool) {
        if let Some(active) = self.active.lock().expect("shell capture").get_mut(key) {
            active.item(item, started)
        }
    }

    fn accepts(&self, key: &TurnKey, call: Option<&str>) -> bool {
        self.active
            .lock()
            .expect("shell capture")
            .get(key)
            .is_some_and(|a| {
                call.map_or_else(|| !a.commands.is_empty(), |id| a.commands.contains(id))
            })
    }

    fn revision(&self, key: &TurnKey, directory: PathBuf, revision: Revision) {
        if let Some(active) = self.active.lock().expect("shell capture").get_mut(key) {
            if active.revisions.len() < MAX_REVISIONS {
                active.revisions.push((directory, revision));
            } else {
                active.batch.incomplete = true
            }
        }
    }

    pub(crate) fn complete(&self, tasks: &OwnedTasks, gateway: Weak<Gateway>, key: TurnKey) {
        let Some(mut active) = self.active.lock().expect("shell capture").remove(&key) else {
            return;
        };
        if !active.ran {
            if let Some(task) = active.baseline {
                task.abort()
            }
            return;
        }
        let Ok(permit) = self.pending.clone().try_acquire_owned() else {
            warn!("shell edit capture busy");
            return;
        };
        let store = self.store.clone();
        let slots = self.slots.clone();
        tasks.spawn_graceful("shell edits", move |_| async move {
            let _pending = permit;
            let _slot = slots.acquire_owned().await?;
            if tokio::time::timeout(Duration::from_secs(5), active.reconcile())
                .await
                .is_err()
            {
                active.batch.incomplete = true;
            }
            if active.batch.changes.is_empty() {
                return Ok(());
            }
            let edits =
                json!({"changes":active.batch.changes,"incomplete":active.batch.incomplete});
            let preview = store.save(key.clone(), edits).await?;
            if let Some(gateway) = gateway.upgrade() {
                gateway
                    .ingest_agent_notification(json!({"method":"item/shellEdits",
                    "params":{"threadId":key.thread_id(),"turnId":key.turn_id(),"edits":preview}}))
                    .await;
            }
            Ok(())
        });
    }
}

#[cfg(test)]
mod tests;
