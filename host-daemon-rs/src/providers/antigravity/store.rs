use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

use crate::storage::private_state;

const RECORD_VERSION: u32 = 1;
const MAX_THREADS: usize = 10_000;
const MAX_STORE_BYTES: u64 = 1 << 30;
const MAX_RECORD_BYTES: u64 = 16 << 20;
const JSON_ESCAPE_FACTOR: u64 = 6;
const TURN_OVERHEAD_BYTES: u64 = 16 << 10;
const PREVIEW_CHARS: usize = 400;
pub(super) const MAX_PROMPT_BYTES: usize = 256 << 10;
pub(super) const MAX_REPLY_BYTES: usize = 1 << 20;
pub(super) const MAX_TITLE_BYTES: usize = 1 << 10;
pub(super) const MAX_CWD_BYTES: usize = 4 << 10;
pub(super) const INTERRUPTED_BY_STOP: &str = "RemoteCoder stopped while this response was running";
pub(super) const UNSAVED_ENDING: &str = "RemoteCoder could not save how this response ended";
const CONVERSATION_FULL: &str =
    "This Antigravity conversation reached RemoteCoder's history limit; start a new conversation";
const STORE_FULL: &str = "RemoteCoder's Antigravity history is full";

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ThreadRecord {
    pub(super) version: u32,
    pub(super) thread_id: String,
    pub(super) session_id: Option<String>,
    pub(super) model: String,
    pub(super) effort: String,
    pub(super) cwd: String,
    pub(super) title: Option<String>,
    pub(super) created_at: i64,
    pub(super) updated_at: i64,
    pub(super) turns: Vec<TurnRecord>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct TurnRecord {
    pub(super) id: String,
    pub(super) user_item_id: String,
    pub(super) agent_item_id: String,
    pub(super) client_id: Option<String>,
    pub(super) input: String,
    pub(super) reply: String,
    pub(super) status: TurnStatus,
    pub(super) error: Option<String>,
    pub(super) started_at_ms: i64,
    pub(super) completed_at_ms: Option<i64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum TurnStatus {
    InProgress,
    Completed,
    Interrupted,
    Failed,
}

impl TurnStatus {
    pub(super) fn wire(self) -> &'static str {
        match self {
            TurnStatus::InProgress => "inProgress",
            TurnStatus::Completed => "completed",
            TurnStatus::Interrupted => "interrupted",
            TurnStatus::Failed => "failed",
        }
    }
}

impl ThreadRecord {
    pub(super) fn new(
        thread_id: String,
        model: String,
        effort: String,
        cwd: String,
        now: i64,
    ) -> Self {
        Self {
            version: RECORD_VERSION,
            thread_id,
            session_id: None,
            model,
            effort,
            cwd,
            title: None,
            created_at: now,
            updated_at: now,
            turns: Vec::new(),
        }
    }

    pub(super) fn turn_in_progress(&self) -> bool {
        self.turns
            .iter()
            .any(|turn| turn.status == TurnStatus::InProgress)
    }

    pub(super) fn turn_mut(&mut self, turn_id: &str) -> Option<&mut TurnRecord> {
        self.turns.iter_mut().find(|turn| turn.id == turn_id)
    }

    pub(super) fn settle_unfinished(
        &mut self,
        status: TurnStatus,
        reason: &str,
        now_ms: i64,
    ) -> bool {
        let mut settled = false;
        for turn in &mut self.turns {
            if turn.status == TurnStatus::InProgress {
                turn.status = status;
                turn.error = Some(reason.to_owned());
                turn.completed_at_ms = Some(now_ms);
                settled = true;
            }
        }
        settled
    }

    pub(super) fn header(&self) -> Header {
        Header {
            thread_id: self.thread_id.clone(),
            title: self.title.clone(),
            first_input: self
                .turns
                .first()
                .map(|turn| turn.input.chars().take(PREVIEW_CHARS).collect()),
            model: self.model.clone(),
            effort: self.effort.clone(),
            cwd: self.cwd.clone(),
            created_at: self.created_at,
            updated_at: self.updated_at,
            last_completed_at: self
                .turns
                .iter()
                .filter_map(|turn| turn.completed_at_ms)
                .max()
                .map(|ms| ms.div_euclid(1000)),
            has_turns: !self.turns.is_empty(),
            file_bytes: 0,
        }
    }
}

#[derive(Clone, Debug)]
pub(super) struct Header {
    pub(super) thread_id: String,
    pub(super) title: Option<String>,
    pub(super) first_input: Option<String>,
    pub(super) model: String,
    pub(super) effort: String,
    pub(super) cwd: String,
    pub(super) created_at: i64,
    pub(super) updated_at: i64,
    pub(super) last_completed_at: Option<i64>,
    pub(super) has_turns: bool,
    file_bytes: u64,
}

#[derive(Default)]
struct Index {
    headers: HashMap<String, Header>,
    unreadable_bytes: u64,
}

impl Index {
    fn total_bytes(&self) -> u64 {
        self.unreadable_bytes
            + self
                .headers
                .values()
                .map(|header| header.file_bytes)
                .sum::<u64>()
    }

    fn admit_publication(&self, thread_id: &str, bytes: u64) -> Result<(), StoreFull> {
        let previous = self.headers.get(thread_id).map(|header| header.file_bytes);
        if previous.is_none() && self.headers.len() >= MAX_THREADS {
            return Err(StoreFull);
        }
        let previous = previous.unwrap_or(0);
        if bytes > previous && self.total_bytes() - previous + bytes > MAX_STORE_BYTES {
            return Err(StoreFull);
        }
        Ok(())
    }
}

#[derive(Debug)]
pub(super) struct StoreFull;

impl std::fmt::Display for StoreFull {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(STORE_FULL)
    }
}

impl std::error::Error for StoreFull {}

pub(super) fn turn_reservation(prompt_bytes: usize) -> u64 {
    JSON_ESCAPE_FACTOR * (prompt_bytes + MAX_REPLY_BYTES + MAX_TITLE_BYTES) as u64
        + TURN_OVERHEAD_BYTES
}

pub(super) struct Store {
    dir: PathBuf,
    index: Mutex<Index>,
    publication: Mutex<()>,
}

impl Store {
    pub(super) fn open(dir: PathBuf, now_ms: i64) -> Result<Self> {
        private_state::ensure_private_directory(&dir)
            .with_context(|| format!("creating Antigravity thread store {}", dir.display()))?;
        let mut index = Index::default();
        let mut records = Vec::new();
        let mut temporaries = HashSet::new();
        for entry in fs::read_dir(&dir)? {
            let name = entry?.file_name().to_string_lossy().into_owned();
            if let Some(target) = name
                .strip_prefix('.')
                .and_then(|rest| rest.split_once(".json."))
                .filter(|_| name.ends_with(".new"))
            {
                temporaries.insert(format!("{}.json", target.0));
            } else if name.ends_with(".json") {
                records.push(dir.join(name));
            }
        }
        for target in temporaries {
            private_state::remove_dead_writer_temporaries(&dir.join(target))?;
        }
        let store = Self {
            dir,
            index: Mutex::default(),
            publication: Mutex::default(),
        };
        for path in records {
            match read_record(&path) {
                Ok((mut record, bytes)) => {
                    let bytes = if record.settle_unfinished(
                        TurnStatus::Interrupted,
                        INTERRUPTED_BY_STOP,
                        now_ms,
                    ) {
                        let settled = encode(&record)?;
                        private_state::replace(&store.path(&record.thread_id), &settled)?;
                        settled.len() as u64
                    } else {
                        bytes
                    };
                    let mut header = record.header();
                    header.file_bytes = bytes;
                    index.headers.insert(record.thread_id.clone(), header);
                }
                Err(error) => {
                    tracing::warn!(path = %path.display(), error = %format!("{error:#}"), "skipping unreadable Antigravity thread record");
                    index.unreadable_bytes +=
                        fs::symlink_metadata(&path).map_or(0, |metadata| metadata.len());
                }
            }
        }
        *store.index.lock().expect("Antigravity index poisoned") = index;
        Ok(store)
    }

    fn path(&self, thread_id: &str) -> PathBuf {
        self.dir.join(format!("{thread_id}.json"))
    }

    pub(super) fn contains(&self, thread_id: &str) -> bool {
        self.index
            .lock()
            .expect("Antigravity index poisoned")
            .headers
            .contains_key(thread_id)
    }

    pub(super) fn admit_thread(&self, running: usize) -> Result<(), &'static str> {
        let index = self.index.lock().expect("Antigravity index poisoned");
        if index.headers.len() >= MAX_THREADS {
            return Err(STORE_FULL);
        }
        let reserved = running as u64 * turn_reservation(MAX_PROMPT_BYTES) + TURN_OVERHEAD_BYTES;
        if index.total_bytes() + reserved > MAX_STORE_BYTES {
            return Err(STORE_FULL);
        }
        Ok(())
    }

    pub(super) fn admit_turn(
        &self,
        thread_id: &str,
        prompt_bytes: usize,
        running: usize,
    ) -> Result<(), &'static str> {
        let index = self.index.lock().expect("Antigravity index poisoned");
        let current = index
            .headers
            .get(thread_id)
            .map_or(0, |header| header.file_bytes);
        if current + turn_reservation(prompt_bytes) > MAX_RECORD_BYTES {
            return Err(CONVERSATION_FULL);
        }
        if index.total_bytes() + running as u64 * turn_reservation(MAX_PROMPT_BYTES)
            > MAX_STORE_BYTES
        {
            return Err(STORE_FULL);
        }
        Ok(())
    }

    pub(super) fn load(&self, thread_id: &str) -> Result<Option<ThreadRecord>> {
        if !self.contains(thread_id) {
            return Ok(None);
        }
        read_record(&self.path(thread_id)).map(|(record, _)| Some(record))
    }

    pub(super) fn effort(&self, thread_id: &str) -> Option<String> {
        self.index
            .lock()
            .expect("Antigravity index poisoned")
            .headers
            .get(thread_id)
            .map(|header| header.effort.clone())
    }

    pub(super) fn save(&self, mut record: ThreadRecord) -> Result<ThreadRecord> {
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        if let Some(effort) = self.effort(&record.thread_id) {
            record.effort = effort;
        }
        self.publish(&record)?;
        Ok(record)
    }

    pub(super) fn save_with_effort(
        &self,
        mut record: ThreadRecord,
        effort: &str,
    ) -> Result<ThreadRecord> {
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        effort.clone_into(&mut record.effort);
        self.publish(&record)?;
        Ok(record)
    }

    pub(super) fn set_effort(&self, thread_id: &str, effort: &str) -> Result<Option<ThreadRecord>> {
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        let Some(mut record) = self.load(thread_id)? else {
            return Ok(None);
        };
        if record.effort != effort {
            effort.clone_into(&mut record.effort);
            self.publish(&record)?;
        }
        Ok(Some(record))
    }

    fn publish(&self, record: &ThreadRecord) -> Result<()> {
        let bytes = encode(record)?;
        self.index
            .lock()
            .expect("Antigravity index poisoned")
            .admit_publication(&record.thread_id, bytes.len() as u64)?;
        private_state::replace(&self.path(&record.thread_id), &bytes)?;
        let mut header = record.header();
        header.file_bytes = bytes.len() as u64;
        self.index
            .lock()
            .expect("Antigravity index poisoned")
            .headers
            .insert(record.thread_id.clone(), header);
        Ok(())
    }

    #[cfg(test)]
    pub(super) fn fill_for_test(&self, threads: usize, bytes: u64) {
        let mut index = self.index.lock().expect("Antigravity index poisoned");
        index.unreadable_bytes = bytes;
        for n in 0..threads {
            let header = ThreadRecord::new(
                format!("antigravity_filler_{n}"),
                String::new(),
                String::new(),
                String::new(),
                0,
            )
            .header();
            index.headers.insert(header.thread_id.clone(), header);
        }
    }

    pub(super) fn headers(&self) -> Vec<Header> {
        let mut headers: Vec<Header> = self
            .index
            .lock()
            .expect("Antigravity index poisoned")
            .headers
            .values()
            .filter(|header| header.has_turns)
            .cloned()
            .collect();
        headers.sort_by(|a, b| {
            b.updated_at
                .cmp(&a.updated_at)
                .then_with(|| a.thread_id.cmp(&b.thread_id))
        });
        headers
    }
}

fn encode(record: &ThreadRecord) -> Result<Vec<u8>> {
    let bytes = serde_json::to_vec(record)?;
    anyhow::ensure!(
        bytes.len() as u64 <= MAX_RECORD_BYTES,
        "the conversation is larger than RemoteCoder's Antigravity history limit"
    );
    Ok(bytes)
}

fn read_record(path: &Path) -> Result<(ThreadRecord, u64)> {
    let bytes = match private_state::read_bounded(path, MAX_RECORD_BYTES) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => anyhow::bail!("the conversation record is missing"),
        Err(error) => anyhow::bail!("the conversation record is unreadable: {error:?}"),
    };
    let record: ThreadRecord = serde_json::from_slice(&bytes)?;
    anyhow::ensure!(
        record.version == RECORD_VERSION,
        "unsupported Antigravity record version {}",
        record.version
    );
    Ok((record, bytes.len() as u64))
}
