mod git;
pub(crate) mod hook;
mod store;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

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

#[cfg(test)]
mod tests;

struct Revision {
    common: PathBuf,
    head: String,
    before: Option<String>,
}

#[derive(Default)]
struct Batch {
    covered: HashSet<PathBuf>,
    changes: Vec<Value>,
    bytes: usize,
    incomplete: bool,
}

impl Batch {
    fn push(&mut self, mut change: Value) {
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
    baseline: Option<JoinHandle<Option<Baseline>>>,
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
                    self.batch.covered.insert(PathBuf::from(path));
                }
            }
        }
    }

    async fn reconcile(&mut self) {
        let mut bases = HashMap::new();
        if let Some(task) = self.baseline.take() {
            if let Ok(Some(base)) = task.await {
                bases.insert(base.root.clone(), base);
            } else {
                self.batch.incomplete = true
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
    slots: Arc<Semaphore>,
    pub(crate) store: store::Store,
}

impl Capture {
    pub(crate) fn new(directory: Option<&Path>) -> Self {
        Self {
            active: Mutex::default(),
            slots: Arc::new(Semaphore::new(4)),
            store: store::Store::new(directory),
        }
    }

    pub(crate) fn start(&self, key: TurnKey, cwd: Option<String>) {
        let mut map = self.active.lock().expect("shell capture");
        if map.len() >= MAX_ACTIVE || map.contains_key(&key) {
            return;
        }
        let mut active = Active::default();
        if let Some(directory) = cwd
            && Path::new(&directory).is_absolute()
            && let Ok(slot) = self.slots.clone().try_acquire_owned()
        {
            active.baseline = Some(tokio::spawn(async move {
                let _permit = slot;
                tokio::time::timeout(
                    Duration::from_secs(2),
                    Baseline::start(Path::new(&directory)),
                )
                .await
                .ok()?
                .ok()?
            }));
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

    pub(crate) fn complete(&self, gateway: Weak<Gateway>, key: TurnKey) {
        let Some(mut active) = self.active.lock().expect("shell capture").remove(&key) else {
            return;
        };
        if !active.ran {
            if let Some(task) = active.baseline {
                task.abort()
            }
            return;
        }
        let Ok(permit) = self.slots.clone().try_acquire_owned() else {
            warn!("shell edit capture busy");
            return;
        };
        let store = self.store.clone();
        tokio::spawn(async move {
            let _slot = permit;
            if tokio::time::timeout(Duration::from_secs(5), active.reconcile())
                .await
                .is_err()
            {
                active.batch.incomplete = true;
            }
            if active.batch.changes.is_empty() {
                return;
            }
            let edits =
                json!({"changes":active.batch.changes,"incomplete":active.batch.incomplete});
            match store.save(key.clone(), edits).await {
                Err(error) => warn!(%error,"saving shell edits failed"),
                Ok(preview) => {
                    if let Some(gateway) = gateway.upgrade() {
                        gateway.ingest_agent_notification(json!({"method":"item/shellEdits",
                        "params":{"threadId":key.thread_id(),"turnId":key.turn_id(),"edits":preview}})).await;
                    }
                }
            }
        });
    }
}
