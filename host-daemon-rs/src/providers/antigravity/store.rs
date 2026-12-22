use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;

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
pub(super) const MAX_STEER_BYTES: usize = 64 << 10;
pub(super) const MAX_THOUGHT_BYTES: usize = 64 << 10;
pub(super) const MAX_SEARCH_QUERY_BYTES: usize = 256;
pub(super) const MAX_CALL_ID_BYTES: usize = 256;
pub(super) const MAX_STEP_DETAILS_BYTES: usize = 8 << 10;
pub(super) const STEP_BUDGET_BYTES: usize = 512 * (MAX_STEP_DETAILS_BYTES + (2 << 10));
const TAIL_BYTES: usize = 512;
pub(super) const INTERRUPTED_BY_STOP: &str = "RemoteCoder stopped while this response was running";
pub(super) const UNSAVED_ENDING: &str = "RemoteCoder could not save how this response ended";
const CONVERSATION_FULL: &str =
    "This Antigravity conversation reached RemoteCoder's history limit; start a new conversation";
const STORE_FULL: &str = "RemoteCoder's Antigravity history is full";
const DEFAULT_ROUTE_FILE: &str = "default-route";
const MAX_DEFAULT_ROUTE_BYTES: u64 = 4 << 10;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct DefaultRoute {
    route: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ThreadRecord {
    pub(super) version: u32,
    pub(super) thread_id: String,
    pub(super) session_id: Option<String>,
    pub(super) model: String,
    pub(super) effort: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) route: Option<String>,
    pub(super) cwd: String,
    pub(super) title: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(super) renamed: bool,
    pub(super) created_at: i64,
    pub(super) updated_at: i64,
    pub(super) turns: Vec<TurnRecord>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct TurnRecord {
    #[serde(default, skip_serializing_if = "TurnKind::is_user")]
    pub(super) kind: TurnKind,
    pub(super) id: String,
    pub(super) user_item_id: String,
    pub(super) agent_item_id: String,
    pub(super) client_id: Option<String>,
    pub(super) input: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) dictation_model_text: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(super) dictation_delivery: Vec<crate::providers::dictation::Delivery>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) dictation_fingerprint: Option<String>,
    #[serde(default, skip_serializing_if = "no_images")]
    pub(super) image_count: u8,
    pub(super) reply: String,
    pub(super) status: TurnStatus,
    pub(super) error: Option<String>,
    pub(super) started_at_ms: i64,
    pub(super) completed_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(super) steps: Vec<Step>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) hidden_steps: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) compactions: Option<u64>,
    #[serde(default, skip_serializing_if = "TurnInspection::is_empty")]
    pub(super) inspection: TurnInspection,
    #[serde(skip)]
    pub(super) step_usage: StepUsage,
    #[serde(skip)]
    pub(super) hidden_thought_open: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) restart: Option<RestartTurn>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) launch: Option<super::routes::TurnLaunch>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) inference_route: Option<super::routes::InferenceRoute>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) applied_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) serving_provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) failure_class: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) selection: Option<TurnSelection>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct TurnInspection {
    pub(super) checkpoint_cursor: Option<i64>,
    pub(super) checkpoint_error_reported: bool,
    pub(super) unhandled_updates: BTreeMap<String, u64>,
}

impl TurnInspection {
    fn is_empty(&self) -> bool {
        self.checkpoint_cursor.is_none()
            && !self.checkpoint_error_reported
            && self.unhandled_updates.is_empty()
    }
}

#[derive(Clone, Debug, Default)]
pub(super) struct StepUsage {
    bytes: Option<usize>,
    thought_bytes: Option<usize>,
    calls: Option<HashMap<String, usize>>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct TurnSelection {
    pub(super) model: String,
    pub(super) effort: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RestartTurn {
    pub(super) session_id: String,
    pub(super) job: bool,
}

fn no_images(count: &u8) -> bool {
    *count == 0
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Step {
    pub(super) id: String,
    pub(super) kind: StepKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) tool_details: Option<Box<ToolDetails>>,
    pub(super) started_at_ms: i64,
    pub(super) completed_at_ms: Option<i64>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ToolDetails {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) projection: Option<ToolProjection>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) process_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) media: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) diff: Option<String>,
    pub(super) title: Option<String>,
    pub(super) arguments: Value,
    pub(super) output: Option<String>,
    pub(super) cwd: Option<String>,
    pub(super) path: Option<String>,
    pub(super) edit: bool,
    pub(super) added: bool,
    pub(super) exit_code: Option<i64>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum ToolProjection {
    Dynamic,
    Command,
    File,
    Mcp { server: String, tool: String },
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(
    tag = "type",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub(super) enum StepKind {
    Steer {
        input: String,
        image_count: u8,
        client_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dictation_model_text: Option<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        dictation_delivery: Vec<crate::providers::dictation::Delivery>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dictation_fingerprint: Option<String>,
    },
    Thought {
        text: String,
    },
    ActivityLimit,
    Compaction,
    Message {
        start: usize,
    },
    Search {
        call_id: String,
        query: String,
        status: ToolStatus,
    },
    Tool {
        call_id: String,
        tool: String,
        status: ToolStatus,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        declined: bool,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum ToolStatus {
    InProgress,
    Completed,
    Failed,
}

impl Step {
    fn retained_bytes(&self) -> usize {
        let bytes = serde_json::to_vec(self)
            .expect("serializable Antigravity step")
            .len();
        bytes + 1 + usize::from(self.completed_at_ms.is_none()) * 16
    }

    pub(super) fn is_stream(&self) -> bool {
        matches!(
            self.kind,
            StepKind::Thought { .. } | StepKind::Message { .. }
        )
    }

    pub(super) fn call_id(&self) -> Option<&str> {
        match &self.kind {
            StepKind::Search { call_id, .. } | StepKind::Tool { call_id, .. } => Some(call_id),
            _ => None,
        }
    }

    pub(super) fn close(&mut self, now_ms: i64) -> bool {
        if self.completed_at_ms.is_some() {
            return false;
        }
        self.completed_at_ms = Some(now_ms);
        if let StepKind::Search { status, .. } | StepKind::Tool { status, .. } = &mut self.kind
            && *status == ToolStatus::InProgress
        {
            *status = ToolStatus::Failed;
        }
        true
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum TurnKind {
    #[default]
    User,
    Compaction,
}

impl TurnKind {
    fn is_user(&self) -> bool {
        *self == Self::User
    }
}

impl TurnRecord {
    pub(super) fn prompt_preview(&self) -> std::borrow::Cow<'_, str> {
        if self.dictation_fingerprint.is_some() {
            "Dictated message".into()
        } else {
            crate::prompt_summary::prompt_summary(&self.input)
        }
    }

    pub(super) fn open_stream(&self) -> Option<&Step> {
        self.steps
            .last()
            .filter(|step| step.is_stream() && step.completed_at_ms.is_none())
    }

    pub(super) fn close_stream(&mut self, now_ms: i64) -> Option<usize> {
        let index = self.steps.len().checked_sub(1)?;
        (self.steps[index].is_stream() && self.close_step(index, now_ms)).then_some(index)
    }

    pub(super) fn close_step(&mut self, index: usize, now_ms: i64) -> bool {
        let step = &mut self.steps[index];
        let before = self.step_usage.bytes.map(|_| step.retained_bytes());
        if !step.close(now_ms) {
            return false;
        }
        if let (Some(bytes), Some(before)) = (&mut self.step_usage.bytes, before) {
            *bytes = *bytes - before + step.retained_bytes();
        }
        true
    }

    pub(super) fn close_steps(&mut self, now_ms: i64) -> Vec<usize> {
        (0..self.steps.len())
            .filter(|&index| self.close_step(index, now_ms))
            .collect()
    }

    pub(super) fn activity_fits(&mut self, candidate: &Step, replacing: Option<usize>) -> bool {
        let previous = replacing.map_or(0, |index| self.steps[index].retained_bytes());
        let next = candidate.retained_bytes();
        (replacing.is_some() && next <= previous)
            || self.activity_growth_fits(next.saturating_sub(previous))
    }

    pub(super) fn activity_fits_with_growth(&mut self, step: &Step, extra: usize) -> bool {
        self.activity_growth_fits(step.retained_bytes() + extra)
    }

    pub(super) fn activity_growth_fits(&mut self, added: usize) -> bool {
        let bytes = *self
            .step_usage
            .bytes
            .get_or_insert_with(|| self.steps.iter().map(Step::retained_bytes).sum());
        self.hidden_steps.is_none() && bytes + added + TAIL_BYTES <= STEP_BUDGET_BYTES
    }

    pub(super) fn extend_thought(&mut self, index: usize, text: &str, encoded_bytes: usize) {
        if let StepKind::Thought { text: retained } = &mut self.steps[index].kind {
            retained.push_str(text);
            if let Some(bytes) = &mut self.step_usage.thought_bytes {
                *bytes += text.len();
            }
            if let Some(bytes) = &mut self.step_usage.bytes {
                *bytes += encoded_bytes;
            }
        }
    }

    pub(super) fn push_step(&mut self, step: Step) {
        if let Some(bytes) = &mut self.step_usage.bytes {
            *bytes += step.retained_bytes();
        }
        if let (Some(calls), Some(id)) = (&mut self.step_usage.calls, step.call_id()) {
            calls.insert(id.to_owned(), self.steps.len());
        }
        self.steps.push(step);
    }

    pub(super) fn replace_step(&mut self, index: usize, step: Step) {
        if let Some(bytes) = &mut self.step_usage.bytes {
            *bytes = *bytes - self.steps[index].retained_bytes() + step.retained_bytes();
        }
        self.steps[index] = step;
    }

    pub(super) fn thought_bytes(&mut self) -> usize {
        *self.step_usage.thought_bytes.get_or_insert_with(|| {
            self.steps
                .iter()
                .map(|step| match &step.kind {
                    StepKind::Thought { text } => text.len(),
                    _ => 0,
                })
                .sum()
        })
    }

    fn cut(&mut self, item_id: &str) -> Result<()> {
        let kept = if item_id == self.user_item_id {
            0
        } else if self.steps.is_empty() && item_id == self.agent_item_id {
            return Ok(());
        } else {
            1 + self
                .steps
                .iter()
                .position(|step| step.id == item_id)
                .with_context(|| format!("item {item_id} is not in Gemini turn {}", self.id))?
        };
        if kept == self.steps.len() && kept > 0 && self.status != TurnStatus::InProgress {
            return Ok(());
        }
        let last = kept.checked_sub(1).map(|index| &self.steps[index]);
        let ended = match last {
            None => self.started_at_ms,
            Some(step) => step.completed_at_ms.with_context(|| {
                format!("item {item_id} is still being written; fork from an earlier one")
            })?,
        };
        let reply_end = self.steps[kept..]
            .iter()
            .find_map(|step| match step.kind {
                StepKind::Message { start } => Some(start),
                _ => None,
            })
            .unwrap_or(if kept == 0 { 0 } else { self.reply.len() });
        self.reply.truncate(reply_end);
        self.steps.truncate(kept);
        self.step_usage = StepUsage::default();
        self.status = TurnStatus::Interrupted;
        self.error = None;
        self.completed_at_ms = Some(ended);
        Ok(())
    }

    pub(super) fn message_text(&self, index: usize) -> &str {
        let StepKind::Message { start } = self.steps[index].kind else {
            return "";
        };
        let end = self.steps[index + 1..]
            .iter()
            .find_map(|step| match step.kind {
                StepKind::Message { start } => Some(start),
                _ => None,
            })
            .unwrap_or(self.reply.len());
        self.reply.get(start..end).unwrap_or_default()
    }

    pub(super) fn step_by_call(&mut self, call_id: &str) -> Option<usize> {
        self.step_usage
            .calls
            .get_or_insert_with(|| {
                self.steps
                    .iter()
                    .enumerate()
                    .filter_map(|(index, step)| step.call_id().map(|id| (id.to_owned(), index)))
                    .collect()
            })
            .get(call_id)
            .copied()
    }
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
            route: None,
            cwd,
            title: None,
            renamed: false,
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
            if turn.status == TurnStatus::InProgress && turn.restart.is_none() {
                turn.status = status;
                turn.error = Some(reason.to_owned());
                turn.completed_at_ms = Some(now_ms);
                turn.close_steps(now_ms);
                settled = true;
            }
        }
        settled
    }

    pub(super) fn cut(&mut self, turn_id: &str, item_id: Option<&str>) -> Result<()> {
        let index = self
            .turns
            .iter()
            .position(|turn| turn.id == turn_id)
            .with_context(|| format!("turn {turn_id} is not in this Gemini conversation"))?;
        self.turns.truncate(index + 1);
        let turn = &mut self.turns[index];
        if let Some(item) = item_id {
            turn.cut(item)?;
        }
        anyhow::ensure!(
            turn.status != TurnStatus::InProgress,
            "turn {turn_id} is still running; fork from one of its finished steps or an earlier turn"
        );
        turn.restart = None;
        let ended = turn.completed_at_ms.unwrap_or(turn.started_at_ms);
        self.updated_at = ended.div_euclid(1000);
        self.session_id = None;
        Ok(())
    }

    pub(super) fn header(&self) -> Header {
        Header {
            thread_id: self.thread_id.clone(),
            title: self.title.clone(),
            renamed: self.renamed,
            first_input: self.turns.first().map(|turn| {
                let display = if turn.dictation_fingerprint.is_some() {
                    "Dictated message"
                } else {
                    &turn.input
                };
                display.chars().take(PREVIEW_CHARS).collect()
            }),
            model: self.model.clone(),
            effort: self.effort.clone(),
            route: self.route.clone(),
            applied_effort: self
                .turns
                .last()
                .filter(|turn| turn.launch.is_some())
                .map(|turn| turn.applied_effort.clone()),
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
            restart_turn: self
                .turns
                .last()
                .filter(|turn| turn.status == TurnStatus::InProgress && turn.restart.is_some())
                .map(|turn| turn.id.clone()),
            file_bytes: 0,
        }
    }
}

#[derive(Clone, Debug)]
pub(super) struct Header {
    pub(super) thread_id: String,
    pub(super) title: Option<String>,
    renamed: bool,
    pub(super) first_input: Option<String>,
    pub(super) model: String,
    pub(super) effort: String,
    pub(super) route: Option<String>,
    pub(super) applied_effort: Option<Option<String>>,
    pub(super) cwd: String,
    pub(super) created_at: i64,
    pub(super) updated_at: i64,
    pub(super) last_completed_at: Option<i64>,
    pub(super) has_turns: bool,
    pub(super) restart_turn: Option<String>,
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
    JSON_ESCAPE_FACTOR
        * (prompt_bytes + MAX_REPLY_BYTES + MAX_TITLE_BYTES + MAX_THOUGHT_BYTES) as u64
        + MAX_PROMPT_BYTES as u64
        + STEP_BUDGET_BYTES as u64
        + MAX_STEER_BYTES as u64
        + TURN_OVERHEAD_BYTES
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct NativeForks {
    version: u8,
    #[serde(skip_serializing_if = "Option::is_none")]
    forked_from: Option<String>,
    discard: Vec<String>,
}

#[derive(Debug)]
pub(super) struct DiscardsFull;

impl std::fmt::Display for DiscardsFull {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("Too many native Gemini forks are waiting for cleanup")
    }
}

impl std::error::Error for DiscardsFull {}

pub(super) fn valid_native_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 256
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
}

pub(super) struct Store {
    dir: PathBuf,
    default_route: Mutex<String>,
    index: Mutex<Index>,
    publication: Mutex<()>,
    native_forks: Mutex<()>,
    #[cfg(test)]
    reached: Mutex<Vec<ThreadRecord>>,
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
        let default_route_path = dir.join(DEFAULT_ROUTE_FILE);
        private_state::remove_dead_writer_temporaries(&default_route_path)?;
        let default_route = read_default_route(&default_route_path)?;
        let store = Self {
            dir,
            default_route: Mutex::new(default_route),
            index: Mutex::default(),
            publication: Mutex::default(),
            native_forks: Mutex::default(),
            #[cfg(test)]
            reached: Mutex::default(),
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

    fn fork_path(&self, thread_id: &str) -> Result<PathBuf> {
        anyhow::ensure!(
            super::valid_thread_id(thread_id),
            "invalid Antigravity thread id"
        );
        Ok(self
            .dir
            .with_file_name("native-forks")
            .join(format!("{thread_id}.json")))
    }

    fn read_forks(path: &Path) -> Result<NativeForks> {
        let bytes = private_state::read_bounded(path, 32 << 10).map_err(|error| match error {
            private_state::ReadError::Io(error) => anyhow::Error::from(error),
            private_state::ReadError::NotRegular => {
                anyhow::anyhow!("Antigravity fork state must be a regular file")
            }
            private_state::ReadError::TooLargeBeforeRead
            | private_state::ReadError::TooLargeAfterRead => {
                anyhow::anyhow!("Antigravity fork state exceeds its size limit")
            }
        })?;
        let Some(bytes) = bytes else {
            return Ok(NativeForks {
                version: 1,
                forked_from: None,
                discard: Vec::new(),
            });
        };
        let forks: NativeForks = serde_json::from_slice(&bytes)?;
        anyhow::ensure!(forks.version == 1, "unknown Antigravity fork state version");
        anyhow::ensure!(
            forks.discard.len() <= 64
                && forks.discard.iter().all(|id| valid_native_id(id))
                && forks
                    .forked_from
                    .as_deref()
                    .is_none_or(super::valid_thread_id),
            "invalid Antigravity fork state"
        );
        Ok(forks)
    }

    fn update_forks(
        &self,
        thread_id: &str,
        edit: impl FnOnce(&mut NativeForks) -> Result<()>,
    ) -> Result<()> {
        let _lock = self
            .native_forks
            .lock()
            .expect("Antigravity native forks poisoned");
        let path = self.fork_path(thread_id)?;
        let mut forks = Self::read_forks(&path)?;
        edit(&mut forks)?;
        private_state::ensure_private_directory(&self.dir.with_file_name("native-forks"))?;
        private_state::replace(&path, &serde_json::to_vec(&forks)?)?;
        Ok(())
    }

    pub(super) fn fork_origin(&self, thread_id: &str) -> Result<Option<String>> {
        Ok(Self::read_forks(&self.fork_path(thread_id)?)?.forked_from)
    }

    pub(super) fn set_fork_origin(&self, thread_id: &str, source: &str) -> Result<()> {
        self.update_forks(thread_id, |forks| {
            forks.forked_from = Some(source.to_owned());
            Ok(())
        })
    }

    pub(super) fn delete_fork_state(&self, thread_id: &str) -> Result<()> {
        let _lock = self
            .native_forks
            .lock()
            .expect("Antigravity native forks poisoned");
        match fs::remove_file(self.fork_path(thread_id)?) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            result => Ok(result?),
        }
    }

    pub(super) fn remove(&self, thread_id: &str) -> Result<()> {
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        match fs::remove_file(self.path(thread_id)) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => return Err(error.into()),
            _ => {}
        }
        self.index
            .lock()
            .expect("Antigravity index poisoned")
            .headers
            .remove(thread_id);
        self.delete_fork_state(thread_id)
    }

    pub(super) fn discards(&self, thread_id: &str) -> Result<Vec<String>> {
        Ok(Self::read_forks(&self.fork_path(thread_id)?)?.discard)
    }

    pub(super) fn add_discard(&self, thread_id: &str, session_id: &str) -> Result<()> {
        anyhow::ensure!(
            valid_native_id(session_id),
            "invalid native Antigravity session id"
        );
        self.update_forks(thread_id, |forks| {
            if !forks.discard.iter().any(|id| id == session_id) {
                anyhow::ensure!(forks.discard.len() < 64, DiscardsFull);
                forks.discard.push(session_id.to_owned());
            }
            Ok(())
        })
    }

    pub(super) fn remove_discards(&self, thread_id: &str, removed: &[String]) -> Result<()> {
        self.update_forks(thread_id, |forks| {
            forks.discard.retain(|id| !removed.contains(id));
            Ok(())
        })
    }

    pub(super) fn default_route(&self) -> String {
        self.default_route
            .lock()
            .expect("Antigravity default route poisoned")
            .clone()
    }

    pub(super) fn set_default_route(&self, route: &str) -> Result<()> {
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        private_state::write_json(
            &self.dir.join(DEFAULT_ROUTE_FILE),
            &DefaultRoute {
                route: route.to_owned(),
            },
        )?;
        route.clone_into(
            &mut self
                .default_route
                .lock()
                .expect("Antigravity default route poisoned"),
        );
        Ok(())
    }

    pub(super) fn restart_turn(&self, thread_id: &str) -> Option<String> {
        self.index
            .lock()
            .expect("Antigravity index poisoned")
            .headers
            .get(thread_id)?
            .restart_turn
            .clone()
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
        record: &mut ThreadRecord,
        prompt: &str,
        running: usize,
    ) -> Result<(), &'static str> {
        let (current, total) = {
            let index = self.index.lock().expect("Antigravity index poisoned");
            let current = index
                .headers
                .get(&record.thread_id)
                .map_or(0, |header| header.file_bytes);
            (current, index.total_bytes())
        };
        let prompt_bytes = serde_json::to_vec(prompt)
            .map_err(|_| CONVERSATION_FULL)?
            .len() as u64;
        let reserve = turn_reservation(0) + prompt_bytes;
        if total + running as u64 * turn_reservation(MAX_PROMPT_BYTES) > MAX_STORE_BYTES {
            return Err(STORE_FULL);
        }
        let room = MAX_RECORD_BYTES.saturating_sub(reserve);
        if current <= room {
            return Ok(());
        }
        let mut size = serde_json::to_vec(record)
            .map_err(|_| CONVERSATION_FULL)?
            .len() as u64;
        for details in record
            .turns
            .iter_mut()
            .flat_map(|turn| &mut turn.steps)
            .filter_map(|step| step.tool_details.as_deref_mut())
        {
            if size <= room {
                return Ok(());
            }
            let renderable = details.media.is_some()
                || matches!(&details.projection, Some(ToolProjection::Mcp { tool, .. })
                    if tool == crate::agents::tools::PUBLISH_VISUAL);
            if renderable {
                continue;
            }
            let measure = |details: &ToolDetails| {
                serde_json::to_vec(details)
                    .expect("serializable tool details")
                    .len() as u64
            };
            let before = measure(details);
            details.arguments = Value::Null;
            details.output = None;
            details.diff = None;
            details.result = None;
            size -= before - measure(details);
        }
        if size > room {
            return Err(CONVERSATION_FULL);
        }
        Ok(())
    }

    pub(super) fn load(&self, thread_id: &str) -> Result<Option<ThreadRecord>> {
        if !self.contains(thread_id) {
            return Ok(None);
        }
        read_record(&self.path(thread_id)).map(|(record, _)| Some(record))
    }

    pub(super) fn sessions(&self) -> Result<Vec<(String, String)>> {
        let threads: Vec<String> = self
            .index
            .lock()
            .expect("Antigravity index poisoned")
            .headers
            .keys()
            .cloned()
            .collect();
        let mut sessions = Vec::new();
        for thread_id in threads {
            if let Some(session) = self.load(&thread_id)?.and_then(|record| record.session_id) {
                sessions.push((thread_id, session));
            }
        }
        Ok(sessions)
    }

    pub(super) fn overlay(&self, record: &mut ThreadRecord) {
        let index = self.index.lock().expect("Antigravity index poisoned");
        let Some(header) = index.headers.get(&record.thread_id) else {
            return;
        };
        header.effort.clone_into(&mut record.effort);
        header.route.clone_into(&mut record.route);
        header.model.clone_into(&mut record.model);
        if header.renamed {
            record.title.clone_from(&header.title);
            record.renamed = true;
        }
    }

    pub(super) fn save(&self, mut record: ThreadRecord) -> Result<ThreadRecord> {
        #[cfg(test)]
        self.reached
            .lock()
            .expect("Antigravity save latch poisoned")
            .push(record.clone());
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        self.overlay(&mut record);
        self.publish(&record)?;
        Ok(record)
    }

    pub(super) fn rename(&self, thread_id: &str, title: &str) -> Result<Option<ThreadRecord>> {
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        let Some(mut record) = self.load(thread_id)? else {
            return Ok(None);
        };
        record.title = Some(title.to_owned());
        record.renamed = true;
        self.publish(&record)?;
        Ok(Some(record))
    }

    pub(super) fn save_selection(
        &self,
        mut record: ThreadRecord,
        model: Option<&str>,
        effort: Option<&str>,
    ) -> Result<ThreadRecord> {
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        self.overlay(&mut record);
        if let Some(model) = model {
            model.clone_into(&mut record.model);
        }
        if let Some(effort) = effort {
            effort.clone_into(&mut record.effort);
        }
        self.publish(&record)?;
        Ok(record)
    }

    pub(super) fn set_selection(
        &self,
        thread_id: &str,
        model: &str,
        effort: Option<&str>,
    ) -> Result<Option<ThreadRecord>> {
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        let Some(mut record) = self.load(thread_id)? else {
            return Ok(None);
        };
        model.clone_into(&mut record.model);
        if let Some(effort) = effort {
            effort.clone_into(&mut record.effort);
        }
        self.publish(&record)?;
        Ok(Some(record))
    }

    pub(super) fn set_route(
        &self,
        thread_id: &str,
        route: Option<String>,
    ) -> Result<Option<ThreadRecord>> {
        let _publication = self
            .publication
            .lock()
            .expect("Antigravity publication poisoned");
        let Some(mut record) = self.load(thread_id)? else {
            return Ok(None);
        };
        if record.route != route {
            record.route = route;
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
    pub(super) fn hold_publications_for_test(&self) -> std::sync::MutexGuard<'_, ()> {
        self.publication
            .lock()
            .expect("Antigravity publication poisoned")
    }

    #[cfg(test)]
    pub(super) fn ending_reached_for_test(&self, thread_id: &str, client_id: &str) -> bool {
        self.reached
            .lock()
            .expect("Antigravity save latch poisoned")
            .iter()
            .filter(|record| record.thread_id == thread_id)
            .flat_map(|record| &record.turns)
            .any(|turn| {
                turn.client_id.as_deref() == Some(client_id)
                    && turn.status != TurnStatus::InProgress
            })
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

    pub(super) fn routes(&self) -> HashMap<String, String> {
        self.index
            .lock()
            .expect("Antigravity index poisoned")
            .headers
            .values()
            .filter_map(|header| Some((header.thread_id.clone(), header.route.clone()?)))
            .collect()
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

fn read_default_route(path: &Path) -> Result<String> {
    let bytes = match private_state::read_bounded(path, MAX_DEFAULT_ROUTE_BYTES) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return Ok(super::routes::AUTO.to_owned()),
        Err(error) => anyhow::bail!("the default Gemini route is unreadable: {error:?}"),
    };
    let stored: DefaultRoute = serde_json::from_slice(&bytes)
        .with_context(|| format!("reading the default Gemini route {}", path.display()))?;
    anyhow::ensure!(
        crate::providers::claude::valid_id(&stored.route),
        "the default Gemini route is invalid"
    );
    Ok(stored.route)
}

fn read_record(path: &Path) -> Result<(ThreadRecord, u64)> {
    let bytes = match private_state::read_bounded(path, MAX_RECORD_BYTES) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => anyhow::bail!("the conversation record is missing"),
        Err(error) => anyhow::bail!("the conversation record is unreadable: {error:?}"),
    };
    let mut record: ThreadRecord = serde_json::from_slice(&bytes)?;
    anyhow::ensure!(
        record.version == RECORD_VERSION,
        "unsupported Antigravity record version {}",
        record.version
    );
    for step in record.turns.iter_mut().flat_map(|turn| &mut turn.steps) {
        if let StepKind::Tool { tool, .. } = &step.kind
            && let Some(details) = step.tool_details.as_deref_mut()
            && matches!(details.projection, Some(ToolProjection::Command))
            && let Some(mcp) = super::timeline::wrapped_mcp(tool, &details.arguments)
        {
            details.projection = Some(mcp);
            details.arguments = details.arguments["Arguments"].take();
            details.cwd = None;
        }
    }
    Ok((record, bytes.len() as u64))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_wrapped_mcp_commands_recover_their_original_tool_on_read() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("record.json");
        let mut record = serde_json::to_value(ThreadRecord::new(
            "thread".into(),
            "model".into(),
            "high".into(),
            "/workspace".into(),
            0,
        ))
        .unwrap();
        let step = |tool: &str| {
            serde_json::json!({
                "id":tool, "startedAtMs":1, "completedAtMs":2,
                "kind":{"type":"tool","callId":tool,"tool":tool,"status":"completed"},
                "toolDetails":{"projection":"command","title":"MCP Tool publish_visual",
                    "arguments":{"ServerName":"remotecoder","ToolName":"publish_visual",
                    "Arguments":{"title":"Plot","path":"/tmp/plot.html"}},
                    "output":"saved","cwd":"/workspace","edit":false,"added":false}
            })
        };
        record["turns"] = serde_json::json!([{"id":"turn","userItemId":"user","agentItemId":"agent",
            "input":"","reply":"","status":"completed","startedAtMs":0,"completedAtMs":3,
            "steps":[step("call_mcp_tool"),step("run_command")]}]);
        private_state::replace(&path, &serde_json::to_vec(&record).unwrap()).unwrap();
        let (stored, _) = read_record(&path).unwrap();
        let turn = &stored.turns[0];
        let recovered = super::super::wire::step_item(turn, 0);
        assert_eq!(recovered["type"], "mcpToolCall");
        assert_eq!(recovered["arguments"]["title"], "Plot");
        assert_eq!(recovered["result"]["content"][0]["text"], "saved");
        assert_eq!(
            super::super::wire::step_item(turn, 1)["type"],
            "commandExecution"
        );
    }

    #[test]
    fn a_cut_keeps_exactly_the_items_through_its_point_and_no_native_session() {
        let stored = || -> ThreadRecord {
            let mut record = serde_json::to_value(ThreadRecord::new(
                "antigravity_00000000-0000-4000-8000-000000000001".into(),
                "gemini-4-neon".into(),
                "high".into(),
                "/workspace".into(),
                0,
            ))
            .unwrap();
            record["sessionId"] = "native".into();
            let message = |id: &str, start: usize| {
                serde_json::json!({"id":id,"startedAtMs":2000,"completedAtMs":3000,
                    "kind":{"type":"message","start":start}})
            };
            let search = serde_json::json!({"id":"search","startedAtMs":4000,"completedAtMs":5000,
                "kind":{"type":"search","callId":"call","query":"moon","status":"completed"}});
            record["turns"] = serde_json::json!([
                {"id":"one","userItemId":"user-1","agentItemId":"agent-1","input":"first",
                 "reply":"plain","status":"completed","startedAtMs":1000,"completedAtMs":1500},
                {"id":"two","userItemId":"user-2","agentItemId":"agent-2","input":"second",
                 "reply":"beforeafter","status":"completed","startedAtMs":2000,"completedAtMs":9000,
                 "steps":[message("agent-2",0),search,message("later",6)]},
                {"id":"three","userItemId":"user-3","agentItemId":"agent-3","input":"third",
                 "reply":"","status":"inProgress","startedAtMs":10000,"completedAtMs":null}
            ]);
            serde_json::from_value(record).unwrap()
        };
        let cut = |turn: &str, item: Option<&str>| {
            let mut record = stored();
            record.cut(turn, item).map(|()| record)
        };
        let shape = |record: &ThreadRecord| {
            let turn = record.turns.last().unwrap();
            (
                record.turns.len(),
                turn.steps.len(),
                turn.reply.clone(),
                turn.status,
                record.updated_at,
                record.session_id.is_none(),
            )
        };
        let whole = (2, 3, "beforeafter".into(), TurnStatus::Completed, 9, true);
        assert_eq!(shape(&cut("two", None).unwrap()), whole);
        assert_eq!(shape(&cut("two", Some("later")).unwrap()), whole);
        for (item, steps, reply, ended) in [
            ("search", 2, "before", 5),
            ("agent-2", 1, "before", 3),
            ("user-2", 0, "", 2),
        ] {
            assert_eq!(
                shape(&cut("two", Some(item)).unwrap()),
                (2, steps, reply.into(), TurnStatus::Interrupted, ended, true),
                "{item}"
            );
        }
        assert_eq!(
            shape(&cut("one", Some("agent-1")).unwrap()),
            (1, 0, "plain".into(), TurnStatus::Completed, 1, true)
        );
        assert!(cut("three", None).is_err());
        assert_eq!(
            shape(&cut("three", Some("user-3")).unwrap()),
            (3, 0, String::new(), TurnStatus::Interrupted, 10, true)
        );
        assert!(cut("two", Some("user-1")).is_err());
        assert!(cut("missing", None).is_err());
    }

    #[test]
    fn long_coding_history_sheds_old_previews_and_keeps_turn_and_step_ids() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path().join("turns"), 0).unwrap();
        let mut record = ThreadRecord::new(
            "antigravity_00000000-0000-4000-8000-000000000001".into(),
            "gemini-4-neon".into(),
            "high".into(),
            "/workspace".into(),
            0,
        );
        record.turns = (0..100)
            .map(|turn| TurnRecord {
                kind: TurnKind::User,
                id: format!("turn-{turn}"),
                user_item_id: format!("user-{turn}"),
                agent_item_id: format!("agent-{turn}"),
                client_id: None,
                input: "edit".into(),
                dictation_model_text: None,
                dictation_delivery: Vec::new(),
                dictation_fingerprint: None,
                image_count: 0,
                reply: "done".into(),
                status: TurnStatus::Completed,
                error: None,
                started_at_ms: 0,
                completed_at_ms: Some(1),
                restart: None,
                launch: None,
                inference_route: None,
                applied_effort: None,
                serving_provider: None,
                failure_class: None,
                selection: None,
                hidden_steps: None,
                compactions: None,
                inspection: Default::default(),
                step_usage: Default::default(),
                hidden_thought_open: false,
                steps: (0..40)
                    .map(|step| Step {
                        id: format!("step-{turn}-{step}"),
                        kind: StepKind::Tool {
                            call_id: format!("call-{step}"),
                            tool: "run_command".into(),
                            status: ToolStatus::Completed,
                            declined: false,
                        },
                        tool_details: Some(Box::new(ToolDetails {
                            projection: Some(ToolProjection::Command),
                            cwd: Some("/workspace".into()),
                            title: Some("pwd".into()),
                            output: Some("x".repeat(2048)),
                            ..ToolDetails::default()
                        })),
                        started_at_ms: 0,
                        completed_at_ms: Some(1),
                    })
                    .collect(),
            })
            .collect();

        store.publish(&record).unwrap();
        assert!(
            serde_json::to_vec(&record).unwrap().len() as u64 + turn_reservation(0)
                > MAX_RECORD_BYTES
        );
        store.admit_turn(&mut record, "another edit", 1).unwrap();
        assert!(
            serde_json::to_vec(&record).unwrap().len() as u64 + turn_reservation(0)
                <= MAX_RECORD_BYTES
        );
        assert_eq!(record.turns.len(), 100);
        assert!(record.turns.iter().all(|turn| turn.steps.len() == 40));
        assert_eq!(record.turns[0].steps[0].id, "step-0-0");
        assert!(
            record.turns[0].steps[0]
                .tool_details
                .as_ref()
                .unwrap()
                .output
                .is_none()
        );
        assert!(
            record.turns[99].steps[39]
                .tool_details
                .as_ref()
                .unwrap()
                .output
                .is_some()
        );
    }
}
