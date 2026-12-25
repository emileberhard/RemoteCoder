use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tracing::warn;

use super::claude::CapacityExceeded;
use super::claude::records::read_record;
use crate::storage::private_state;

const VERSION: u32 = 1;
const EXTENSION: &str = "queue";
pub(crate) const MAX_ENTRY_BYTES: usize = 1 << 20;
pub(crate) const MAX_THREAD_ENTRIES: usize = 100;
pub(crate) const MAX_THREAD_BYTES: usize = 8 << 20;
pub(crate) const MAX_TOTAL_BYTES: u64 = 32 << 20;
pub(crate) const MAX_THREADS: usize = 256;
pub(crate) const MAX_START_FAILURES: u8 = 3;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct QueuedMessage {
    pub id: String,
    pub input: Value,
    #[serde(default, skip_serializing_if = "Delivery::is_queued")]
    pub delivery: Delivery,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub failures: u8,
}

fn is_zero(value: &u8) -> bool {
    *value == 0
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Delivery {
    #[default]
    Queued,
    Starting,
    Written,
}

impl Delivery {
    fn is_queued(&self) -> bool {
        *self == Self::Queued
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct QueueHold {
    pub message: String,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct Queue {
    pub entries: Vec<QueuedMessage>,
    pub hold: Option<QueueHold>,
}

impl Queue {
    pub(crate) fn entry(&self, id: &str) -> Option<&QueuedMessage> {
        self.entries.iter().find(|entry| entry.id == id)
    }

    pub(crate) fn add(&mut self, id: String, input: Value) -> Option<Addition> {
        if let Some(existing) = self.entry(&id) {
            return (existing.input == input).then(|| Addition {
                message: existing.clone(),
                new: false,
            });
        }
        let message = QueuedMessage {
            id,
            input,
            delivery: Delivery::Queued,
            failures: 0,
        };
        self.entries.push(message.clone());
        Some(Addition { message, new: true })
    }

    pub(crate) fn remove(&mut self, id: &str) -> bool {
        let previous = self.entries.len();
        self.entries.retain(|entry| entry.id != id);
        if self.entries.is_empty() {
            self.hold = None;
        }
        self.entries.len() != previous
    }

    pub(crate) fn count_start_failure(
        &mut self,
        id: &str,
        persistent: Option<&str>,
        exhausted: impl FnOnce() -> String,
    ) -> Option<String> {
        let head = self
            .entries
            .first_mut()
            .filter(|head| head.id == id && head.delivery == Delivery::Queued)?;
        head.failures = head.failures.saturating_add(1);
        let message = match persistent {
            Some(message) => message.to_owned(),
            None if head.failures >= MAX_START_FAILURES => exhausted(),
            None => return None,
        };
        head.failures = 0;
        if self.hold.is_some() {
            return None;
        }
        self.hold = Some(QueueHold {
            message: message.clone(),
        });
        Some(message)
    }

    fn lists_like(&self, other: &Queue) -> bool {
        self.hold == other.hold
            && self.entries.len() == other.entries.len()
            && self
                .entries
                .iter()
                .zip(&other.entries)
                .all(|(entry, other)| entry.id == other.id && entry.input == other.input)
    }

    fn is_empty(&self) -> bool {
        self.entries.is_empty() && self.hold.is_none()
    }
}

pub(crate) struct Addition {
    pub message: QueuedMessage,
    pub new: bool,
}

pub(crate) struct Edit<T> {
    pub result: T,
    pub listing_changed: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Document {
    version: u32,
    thread_id: String,
    entries: Vec<QueuedMessage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hold: Option<QueueHold>,
}

#[derive(Default)]
struct Occupant {
    thread: Option<String>,
    stored: Option<u64>,
    reserved: Option<u64>,
}

impl Occupant {
    fn bytes(&self) -> u64 {
        self.stored.max(self.reserved).unwrap_or(0)
    }
}

#[derive(Debug)]
pub(crate) struct QueueWriteUncertain;

impl std::fmt::Display for QueueWriteUncertain {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("the Claude queue file change could not be confirmed")
    }
}

pub(crate) struct QueuedMessages {
    directory: PathBuf,
    occupants: Mutex<HashMap<PathBuf, Occupant>>,
}

#[cfg(test)]
pub(crate) fn path(home: &Path, thread_id: &str) -> PathBuf {
    queue_path(
        &super::claude::conversation_index::history_directory(home),
        thread_id,
    )
}

fn queue_path(directory: &Path, thread_id: &str) -> PathBuf {
    let key = crate::ids::sha256_hex(thread_id.as_bytes());
    directory.join(format!("{key}.{EXTENSION}"))
}

impl QueuedMessages {
    pub(crate) fn open(directory: PathBuf) -> Self {
        let mut occupants = HashMap::new();
        match std::fs::read_dir(&directory) {
            Ok(entries) => {
                for entry in entries.flatten() {
                    let file = entry.path();
                    if file.extension().and_then(|extension| extension.to_str()) != Some(EXTENSION)
                    {
                        continue;
                    }
                    let bytes = entry.metadata().map(|metadata| metadata.len()).unwrap_or(0);
                    let thread = match read_document(&file) {
                        Ok(Some(document)) => Some(document.thread_id),
                        Ok(None) => continue,
                        Err(error) => {
                            warn!(file = %file.display(), error = %format!("{error:#}"), "Queued messages are unreadable");
                            None
                        }
                    };
                    occupants.insert(
                        file,
                        Occupant {
                            thread,
                            stored: Some(bytes),
                            reserved: None,
                        },
                    );
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => {
                warn!(directory = %directory.display(), %error, "Queued messages could not be listed");
            }
        }
        Self {
            directory,
            occupants: Mutex::new(occupants),
        }
    }

    fn occupants(&self) -> std::sync::MutexGuard<'_, HashMap<PathBuf, Occupant>> {
        self.occupants
            .lock()
            .expect("queued message occupancy poisoned")
    }

    pub(crate) fn threads(&self) -> Vec<String> {
        self.occupants()
            .values()
            .filter(|occupant| occupant.stored.is_some())
            .filter_map(|occupant| occupant.thread.clone())
            .collect()
    }

    pub(crate) fn has(&self, thread_id: &str) -> bool {
        self.occupants()
            .get(&queue_path(&self.directory, thread_id))
            .is_some_and(|occupant| occupant.stored.is_some())
    }

    pub(crate) fn load(&self, thread_id: &str) -> Result<Queue> {
        let file = queue_path(&self.directory, thread_id);
        Ok(read_queue(&file, thread_id)?.unwrap_or_default())
    }

    pub(crate) async fn read(self: &Arc<Self>, thread_id: &str) -> Result<Queue> {
        let store = Arc::clone(self);
        let thread = thread_id.to_owned();
        tokio::task::spawn_blocking(move || store.load(&thread))
            .await
            .context("queue worker failed")?
    }

    pub(crate) async fn edit<T: Send + 'static>(
        self: &Arc<Self>,
        thread_id: &str,
        operation: impl FnOnce(&mut Queue) -> Result<T> + Send + 'static,
    ) -> Result<Edit<T>> {
        let store = Arc::clone(self);
        let thread = thread_id.to_owned();
        tokio::task::spawn_blocking(move || {
            store.update(&thread, |queue| {
                let previous = queue.clone();
                let result = operation(queue)?;
                Ok(Edit {
                    result,
                    listing_changed: !queue.lists_like(&previous),
                })
            })
        })
        .await
        .map_err(|error| anyhow::Error::from(error).context(QueueWriteUncertain))?
    }

    pub(crate) fn update<T>(
        &self,
        thread_id: &str,
        operation: impl FnOnce(&mut Queue) -> Result<T>,
    ) -> Result<T> {
        private_state::transaction(
            &queue_path(&self.directory, thread_id),
            "Queued messages have no parent directory",
            |file| Ok(read_queue(file, thread_id)?.unwrap_or_default()),
            |queue| {
                let previous = queue.clone();
                let result = operation(queue)?;
                Ok((result, *queue != previous))
            },
            |file, queue| self.save(thread_id, file, queue),
        )
    }

    fn save(&self, thread_id: &str, file: &Path, queue: &Queue) -> Result<()> {
        if queue.is_empty() {
            match std::fs::remove_file(file) {
                Ok(()) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(anyhow::Error::from(error).context(QueueWriteUncertain)),
            }
            self.occupants().remove(file);
            return Ok(());
        }
        let encoded = encode(thread_id, queue)?;
        self.reserve(thread_id, file, encoded.len() as u64)?;
        let written = private_state::replace(file, &encoded);
        let stored = match &written {
            Ok(()) => Some(encoded.len() as u64),
            Err(_) => std::fs::metadata(file).ok().map(|metadata| metadata.len()),
        };
        let mut occupants = self.occupants();
        match stored {
            Some(bytes) => {
                let occupant = occupants.entry(file.to_owned()).or_default();
                occupant.thread = Some(thread_id.to_owned());
                occupant.stored = Some(bytes);
                occupant.reserved = None;
            }
            None => {
                occupants.remove(file);
            }
        }
        written.context(QueueWriteUncertain)
    }

    fn reserve(&self, thread_id: &str, file: &Path, bytes: u64) -> Result<()> {
        let mut occupants = self.occupants();
        let others = occupants
            .iter()
            .filter(|(path, _)| path.as_path() != file)
            .map(|(_, occupant)| occupant.bytes())
            .collect::<Vec<_>>();
        if !occupants.contains_key(file) && others.len() >= MAX_THREADS {
            return Err(CapacityExceeded {
                resource: "conversations with queued messages",
                limit: MAX_THREADS,
            }
            .into());
        }
        if others.iter().sum::<u64>() + bytes > MAX_TOTAL_BYTES {
            return Err(CapacityExceeded {
                resource: "queued message bytes",
                limit: MAX_TOTAL_BYTES as usize,
            }
            .into());
        }
        let occupant = occupants.entry(file.to_owned()).or_default();
        occupant.thread = Some(thread_id.to_owned());
        occupant.reserved = Some(bytes);
        Ok(())
    }
}

pub(crate) fn check_entry(input: &Value) -> Result<(), CapacityExceeded> {
    if !matches!(
        crate::wire::json::encoded_len_at_most(input, MAX_ENTRY_BYTES),
        Ok(Some(_))
    ) {
        return Err(CapacityExceeded {
            resource: "queued message bytes per message",
            limit: MAX_ENTRY_BYTES,
        });
    }
    Ok(())
}

fn encode(thread_id: &str, queue: &Queue) -> Result<Vec<u8>> {
    if queue.entries.len() > MAX_THREAD_ENTRIES {
        return Err(CapacityExceeded {
            resource: "queued messages per conversation",
            limit: MAX_THREAD_ENTRIES,
        }
        .into());
    }
    let encoded = serde_json::to_vec(&Document {
        version: VERSION,
        thread_id: thread_id.to_owned(),
        entries: queue.entries.clone(),
        hold: queue.hold.clone(),
    })?;
    if encoded.len() > MAX_THREAD_BYTES {
        return Err(CapacityExceeded {
            resource: "queued message bytes per conversation",
            limit: MAX_THREAD_BYTES,
        }
        .into());
    }
    Ok(encoded)
}

fn read_document(file: &Path) -> Result<Option<Document>> {
    let Some(data) = read_record(file, MAX_THREAD_BYTES as u64)? else {
        return Ok(None);
    };
    let document: Document = serde_json::from_slice(&data)
        .with_context(|| format!("invalid Claude queued messages {}", file.display()))?;
    ensure!(
        document.version == VERSION,
        "Claude queued messages {} have unsupported version {}",
        file.display(),
        document.version
    );
    Ok(Some(document))
}

fn read_queue(file: &Path, thread_id: &str) -> Result<Option<Queue>> {
    let Some(document) = read_document(file)? else {
        return Ok(None);
    };
    ensure!(
        document.thread_id == thread_id,
        "Claude queued messages {} belong to another thread",
        file.display()
    );
    Ok(Some(Queue {
        entries: document.entries,
        hold: document.hold,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn message(id: &str, text: &str) -> QueuedMessage {
        QueuedMessage {
            id: id.to_owned(),
            input: json!([{"type":"text","text":text}]),
            delivery: Delivery::Queued,
            failures: 0,
        }
    }

    fn store() -> (tempfile::TempDir, QueuedMessages) {
        let home = tempfile::TempDir::new().unwrap();
        let store = QueuedMessages::open(
            super::super::claude::conversation_index::history_directory(home.path()),
        );
        (home, store)
    }

    #[test]
    fn transactions_persist_only_committed_changes_and_remove_emptied_queues() {
        let (home, store) = store();
        store
            .update("claude_a", |queue| {
                queue.entries.push(message("first", "one"));
                Ok(())
            })
            .unwrap();
        let failed: Result<()> = store.update("claude_a", |queue| {
            queue.entries.push(message("second", "two"));
            anyhow::bail!("refused")
        });
        assert!(failed.is_err());
        let reopened = QueuedMessages::open(
            super::super::claude::conversation_index::history_directory(home.path()),
        );
        assert_eq!(reopened.threads(), vec!["claude_a".to_owned()]);
        assert_eq!(
            reopened.load("claude_a").unwrap().entries,
            vec![message("first", "one")]
        );

        reopened
            .update("claude_a", |queue| {
                queue.entries.clear();
                queue.hold = Some(QueueHold {
                    message: "Paused".to_owned(),
                });
                Ok(())
            })
            .unwrap();
        assert!(reopened.has("claude_a"));
        assert_eq!(
            reopened.load("claude_a").unwrap().hold.unwrap().message,
            "Paused"
        );

        reopened
            .update("claude_a", |queue| {
                queue.hold = None;
                Ok(())
            })
            .unwrap();
        assert!(!reopened.has("claude_a"));
        assert!(!path(home.path(), "claude_a").exists());
        assert!(
            QueuedMessages::open(super::super::claude::conversation_index::history_directory(
                home.path()
            ))
            .threads()
            .is_empty()
        );
    }

    #[test]
    fn occupancy_reads_never_wait_for_another_threads_queue_transaction() {
        let (_home, store) = store();
        store
            .update("claude_a", |queue| {
                queue.entries.push(message("first", "one"));
                Ok(())
            })
            .unwrap();
        let observed = store
            .update("claude_b", |queue| {
                queue.entries.push(message("second", "two"));
                Ok((
                    store.has("claude_a"),
                    store.has("claude_b"),
                    store.threads(),
                ))
            })
            .unwrap();
        assert_eq!(observed, (true, false, vec!["claude_a".to_owned()]));
        assert!(store.has("claude_b"));
    }

    #[test]
    fn caps_refuse_growth_with_typed_capacity_and_keep_the_previous_queue() {
        let (_home, store) = store();
        let refused = |error: anyhow::Error| error.downcast::<CapacityExceeded>().unwrap().resource;

        store
            .update("claude_a", |queue| {
                queue.entries = (0..MAX_THREAD_ENTRIES)
                    .map(|index| message(&format!("m{index}"), "x"))
                    .collect();
                Ok(())
            })
            .unwrap();
        let error = store
            .update("claude_a", |queue| {
                queue.entries.push(message("overflow", "x"));
                Ok(())
            })
            .unwrap_err();
        assert_eq!(refused(error), "queued messages per conversation");
        assert_eq!(
            store.load("claude_a").unwrap().entries.len(),
            MAX_THREAD_ENTRIES
        );

        let large = "y".repeat(MAX_ENTRY_BYTES - 64);
        let error = store
            .update("claude_b", |queue| {
                queue.entries = (0..9)
                    .map(|index| message(&format!("b{index}"), &large))
                    .collect();
                Ok(())
            })
            .unwrap_err();
        assert_eq!(refused(error), "queued message bytes per conversation");
        assert!(!store.has("claude_b"));

        let (_home, store) = self::store();
        let directory = store.directory.clone();
        let add = |store: &QueuedMessages, thread: &str, bytes: usize| {
            store.update(thread, |queue| {
                queue.entries.push(message("m", &"x".repeat(bytes)));
                Ok(())
            })
        };
        add(&store, "claude_0", 1).unwrap();
        std::fs::File::create(directory.join("large.queue"))
            .unwrap()
            .set_len(MAX_TOTAL_BYTES - 4096)
            .unwrap();
        let store = QueuedMessages::open(directory.clone());
        add(&store, "claude_1", 3072).unwrap();
        let error = add(&store, "claude_c", 2048).unwrap_err();
        assert_eq!(refused(error), "queued message bytes");
        assert!(!store.has("claude_c"));

        for filler in 3..MAX_THREADS {
            std::fs::write(directory.join(format!("{filler}.queue")), "").unwrap();
        }
        let store = QueuedMessages::open(directory);
        let error = add(&store, "claude_extra", 1).unwrap_err();
        assert_eq!(refused(error), "conversations with queued messages");
        add(&store, "claude_0", 1).unwrap();
    }

    #[test]
    fn an_oversized_message_is_refused_before_it_reaches_the_store() {
        assert!(check_entry(&json!([{"type":"text","text":"small"}])).is_ok());
        let error =
            check_entry(&json!([{"type":"text","text":"z".repeat(MAX_ENTRY_BYTES)}])).unwrap_err();
        assert_eq!(error.limit, MAX_ENTRY_BYTES);
    }

    #[test]
    fn unknown_fields_and_versions_fail_visibly_and_are_never_overwritten() {
        let (home, store) = store();
        let file = path(home.path(), "claude_a");
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let foreign = json!({"version":2,"threadId":"claude_a","entries":[]}).to_string();
        std::fs::write(&file, &foreign).unwrap();
        assert!(store.load("claude_a").is_err());
        assert!(
            store
                .update("claude_a", |queue| {
                    queue.entries.push(message("m", "x"));
                    Ok(())
                })
                .is_err()
        );
        assert_eq!(std::fs::read_to_string(&file).unwrap(), foreign);

        std::fs::write(
            &file,
            json!({"version":1,"threadId":"claude_a","entries":[],"extra":true}).to_string(),
        )
        .unwrap();
        assert!(store.load("claude_a").is_err());
        let reopened = QueuedMessages::open(
            super::super::claude::conversation_index::history_directory(home.path()),
        );
        assert!(reopened.threads().is_empty());
        assert!(reopened.has("claude_a"));
    }
}

enum Drain {
    Requested,
    Running { again: bool },
}

#[derive(Default)]
pub(crate) struct QueueDrains {
    threads: std::sync::Mutex<HashMap<String, Drain>>,
    deferrals: std::sync::Mutex<HashMap<String, String>>,
    ready: tokio::sync::Notify,
}

impl QueueDrains {
    fn threads(&self) -> std::sync::MutexGuard<'_, HashMap<String, Drain>> {
        self.threads.lock().expect("queue drains poisoned")
    }

    fn deferrals(&self) -> std::sync::MutexGuard<'_, HashMap<String, String>> {
        self.deferrals.lock().expect("queue deferrals poisoned")
    }

    pub(crate) fn request(&self, thread_id: &str) {
        let mut threads = self.threads();
        match threads.get_mut(thread_id) {
            Some(Drain::Running { again }) => *again = true,
            Some(Drain::Requested) => {}
            None => {
                threads.insert(thread_id.to_owned(), Drain::Requested);
                self.ready.notify_one();
            }
        }
    }

    pub(crate) fn request_all(&self, messages: &QueuedMessages) {
        let threads = messages.threads();
        self.deferrals()
            .retain(|thread, _| threads.contains(thread));
        for thread in &threads {
            self.request(thread);
        }
    }

    pub(crate) fn defer(&self, thread_id: &str, reason: &str) -> bool {
        self.deferrals()
            .insert(thread_id.to_owned(), reason.to_owned())
            .is_none_or(|last| last != reason)
    }

    pub(crate) fn forget_deferral(&self, thread_id: &str) {
        self.deferrals().remove(thread_id);
    }

    #[cfg(test)]
    pub(crate) fn deferral(&self, thread_id: &str) -> Option<String> {
        self.deferrals().get(thread_id).cloned()
    }

    pub(crate) async fn next(&self) -> Vec<String> {
        loop {
            let ready = self.ready.notified();
            let started = self
                .threads()
                .iter_mut()
                .filter(|(_, drain)| matches!(drain, Drain::Requested))
                .map(|(thread, drain)| {
                    *drain = Drain::Running { again: false };
                    thread.clone()
                })
                .collect::<Vec<_>>();
            if !started.is_empty() {
                return started;
            }
            ready.await;
        }
    }

    pub(crate) fn finish(&self, thread_id: &str) -> bool {
        let mut threads = self.threads();
        if let Some(Drain::Running { again }) = threads.get_mut(thread_id)
            && *again
        {
            *again = false;
            return true;
        }
        threads.remove(thread_id);
        false
    }
}

#[derive(Debug)]
pub(crate) enum QueuedOutcome {
    Started(String),
    Waiting,
    Changed,
    Failed {
        error: crate::rpc::RpcError,
        held: Option<String>,
    },
}

#[derive(Debug)]
pub(crate) enum QueueAddError {
    Invalid(String),
    Started,
    Conflict,
    Failed(anyhow::Error),
}
