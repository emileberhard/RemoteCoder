use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::{StreamExt, stream::FuturesUnordered};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::AsyncReadExt;
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use super::acp::{AcpError, AcpEvent, AcpProcess, PendingResponse};
use super::quota::{self, QuotaHandle};
use super::store::{
    Header, INTERRUPTED_BY_STOP, MAX_CWD_BYTES, MAX_PROMPT_BYTES, MAX_REPLY_BYTES, MAX_STEER_BYTES,
    MAX_TITLE_BYTES, RestartTurn, StepKind, Store, StoreFull, ThreadRecord, ToolProjection,
    TurnRecord, TurnStatus, UNSAVED_ENDING,
};
use super::{
    AntigravitySettings, NEON_MODEL, bounded_prefix, new_thread_id, timeline, valid_thread_id, wire,
};
use crate::agents::mcp::{McpTokenLease, McpTokens};
use crate::providers::claude::projection::{
    ItemsListParams, ItemsView, SortDirection, TurnsListParams, paginate,
};
use crate::providers::input::{UserInput, wrap_app_context};
use crate::rpc::RpcError;
use crate::rpc::error::{ErrorKind, RpcCode, RpcData};
use crate::wire::gateway::ConversationSettingsUpdate;

mod jobs;

pub(crate) use jobs::{JobRefusal, JobTurn};

const MAX_ACTIVE_TURNS: usize = 8;
const INITIALIZE_LIMIT: Duration = Duration::from_secs(30);
const SESSION_LIMIT: Duration = Duration::from_secs(60);
const CONFIG_LIMIT: Duration = Duration::from_secs(30);
const RESTART_CANCEL_LIMIT: Duration = Duration::from_secs(3);
const CANCEL_LIMIT: Duration = Duration::from_secs(10);
const DISCOVERY_RETRY: Duration = Duration::from_secs(300);
const DISCOVERY_ATTEMPTS: u32 = 6;
const SHUTDOWN_LIMIT: Duration = Duration::from_secs(10);
const MAX_LIST_LIMIT: usize = 200;
const DEFAULT_EFFORT: &str = "high";
const RECOVERY_NOTICE: &str = "RemoteCoder recovery notice: a planned gateway restart interrupted the current turn. Check your native session history for the original request below. If it is there, continue its remaining work. If it is missing, handle it now as the user's request. First inspect prior tool results and the current workspace state. Commands may have produced effects before being interrupted. Check any uncertain effect before retrying and never repeat completed file edits, commands, messages or other side effects. If you cannot determine whether an action already took effect, leave it alone and explain the uncertainty.";
const REPLY_TOO_LONG: &str = "Gemini's reply passed RemoteCoder's 1 MiB limit, so RemoteCoder stopped it and kept the first part";

pub(crate) enum AntigravityEvent {
    Notification(Value),
    CompletionAlert {
        thread_id: String,
        turn_id: String,
        status: &'static str,
        prompt: String,
        reply: Option<String>,
        cwd: String,
    },
    ActiveTurnsChanged,
    QuotaChanged,
    SessionContextUnavailable {
        thread_id: String,
    },
}

fn steer_turn_not_running(thread_id: &str, turn_id: &str) -> RpcError {
    RpcError::turn_not_running(
        "This Antigravity response is not running",
        thread_id,
        Some(turn_id),
    )
}

struct SteerRequest {
    input: TurnRequest,
    result: oneshot::Sender<Result<Value, RpcError>>,
}

pub(crate) struct ActiveTurnInfo {
    pub(crate) thread_id: String,
    pub(crate) turn_id: String,
    pub(crate) started_at_ms: i64,
    pub(crate) prompt_preview: String,
}

pub(crate) struct TurnRequest {
    pub(crate) thread_id: String,
    pub(crate) text: String,
    pub(crate) image_count: u8,
    pub(crate) prompt: Vec<Value>,
    pub(crate) session_context: String,
    pub(crate) coordination_socket: Option<PathBuf>,
    pub(crate) client_id: Option<String>,
    pub(crate) model: Option<String>,
    pub(crate) effort: Option<String>,
}

impl TurnRequest {
    pub(crate) fn from_params(params: &Value) -> Result<Self, RpcError> {
        let thread_id = params
            .get("threadId")
            .and_then(Value::as_str)
            .filter(|thread| valid_thread_id(thread))
            .ok_or_else(|| invalid("threadId must name an Antigravity conversation"))?;
        let input = UserInput::from_input_items(params.get("input"))
            .map_err(|message| invalid(&message))?;
        if input.is_empty() {
            return Err(invalid("input text or image is required"));
        }
        let mut text = input.text;
        let mut prompt = Vec::new();
        if text.trim().is_empty() {
            text.clear();
        } else {
            validate_text(&text)?;
            prompt.push(json!({"type": "text", "text": text}));
        }
        let image_count = input.images.len();
        if image_count > 16 {
            return Err(invalid(
                "At most 16 images can be attached to a Gemini turn",
            ));
        }
        prompt.extend(input.images.into_iter().map(|image| {
            json!({"type": "image", "mimeType": image.media_type, "data": image.base64_data})
        }));
        if let Some(context) = params.get("additionalContext").and_then(Value::as_object) {
            let context: Vec<_> = context
                .values()
                .filter_map(|entry| entry["value"].as_str())
                .collect();
            if !context.is_empty() {
                let context = context.join("\n\n");
                if context.len() > MAX_PROMPT_BYTES {
                    return Err(invalid("Antigravity application context exceeds 256 KiB"));
                }
                prompt.push(json!({"type":"text","text":wrap_app_context(&context)}));
            }
        }
        Ok(Self {
            thread_id: thread_id.to_owned(),
            text,
            image_count: image_count as u8,
            prompt,
            session_context: String::new(),
            coordination_socket: None,
            client_id: string_param(params, "clientUserMessageId"),
            model: string_param(params, "model"),
            effort: string_param(params, "effort"),
        })
    }
}

pub(crate) fn validate_text(text: &str) -> Result<(), RpcError> {
    if text.trim().is_empty() {
        return Err(invalid("input text is required"));
    }
    if text.trim_start().starts_with('/') {
        return Err(invalid(
            "Antigravity messages can't start with / because it treats them as CLI commands",
        ));
    }
    if text.len() > MAX_PROMPT_BYTES {
        return Err(RpcError::new(
            RpcCode::Capacity,
            "Antigravity messages are limited to 256 KiB",
        ));
    }
    Ok(())
}

enum Refusal {
    Retry(RpcError),
    Final(RpcError),
}

impl Refusal {
    fn into_error(self) -> RpcError {
        match self {
            Self::Retry(error) | Self::Final(error) => error,
        }
    }
}

#[derive(Clone)]
struct ModelOffer {
    display_name: String,
    efforts: Vec<String>,
    default_effort: String,
}

#[derive(Default)]
struct Catalog {
    offer: Option<ModelOffer>,
    configuration_seen: bool,
    plan: Option<String>,
    error: Option<String>,
    healthy: Option<bool>,
    discovering: bool,
    discovery_attempts: u32,
    discovered_at: Option<Instant>,
}

enum Slot {
    Starting,
    Running(ActiveTurn),
}

struct ActiveTurn {
    turn_id: String,
    process: Option<crate::platform::process::ProcessInstance>,
    steer: mpsc::Sender<SteerRequest>,
    started_at_ms: i64,
    prompt_preview: String,
    stop: CancellationToken,
    record: Arc<Mutex<ThreadRecord>>,
    finished: watch::Receiver<bool>,
}

struct TurnContext {
    thread_id: String,
    turn_id: String,
    prompt: Vec<Value>,
    session_context: String,
    coordination_socket: Option<PathBuf>,
    cwd: PathBuf,
    model: String,
    effort: String,
    session_id: Option<String>,
    record: Arc<Mutex<ThreadRecord>>,
    stop: CancellationToken,
    finished: watch::Sender<bool>,
    recovery_ready: Option<watch::Receiver<bool>>,
    recovery_requires_job_route: bool,
}

struct OpenSession {
    process: AcpProcess,
    events: mpsc::Receiver<AcpEvent>,
    session_id: String,
    token: McpTokenLease,
}

#[derive(Default)]
struct StreamState {
    overflowed: bool,
}

enum Outcome {
    Completed,
    Suspended,
    Interrupted(Option<String>),
    Failed(String),
}

pub(crate) struct Antigravity {
    settings: AntigravitySettings,
    account: String,
    mcp_tokens: McpTokens,
    tool_media: Option<crate::storage::tool_media::ToolMediaStore>,
    store: Arc<Store>,
    active: Mutex<HashMap<String, Slot>>,
    catalog: Mutex<Catalog>,
    titles: tokio::sync::Mutex<()>,
    events: mpsc::Sender<AntigravityEvent>,
    quota: QuotaHandle,
    closing: CancellationToken,
    restarting: CancellationToken,
    admission: tokio::sync::Mutex<()>,
    tasks: TaskTracker,
}

impl Antigravity {
    pub(crate) async fn start(
        settings: AntigravitySettings,
        events: mpsc::Sender<AntigravityEvent>,
        mcp_tokens: McpTokens,
        tool_media: Option<crate::storage::tool_media::ToolMediaStore>,
    ) -> anyhow::Result<Arc<Self>> {
        let migration_settings = settings.clone();
        tokio::task::spawn_blocking(move || super::migration::migrate(&migration_settings))
            .await??;
        let account = nix::unistd::User::from_uid(nix::unistd::getuid())?
            .map(|user| user.name)
            .ok_or_else(|| anyhow::anyhow!("the OS account has no passwd entry"))?;
        let store = Arc::new(Store::open(
            settings.threads_dir(),
            crate::time::unix_millis(),
        )?);
        let closing = CancellationToken::new();
        let tasks = TaskTracker::new();
        let quota = quota::spawn_actor(
            &tasks,
            closing.clone(),
            settings.clone(),
            account.clone(),
            events.clone(),
        );
        let provider = Arc::new(Self {
            settings,
            account,
            mcp_tokens,
            tool_media,
            store,
            active: Mutex::default(),
            catalog: Mutex::default(),
            titles: tokio::sync::Mutex::default(),
            events,
            quota,
            closing,
            restarting: CancellationToken::new(),
            admission: tokio::sync::Mutex::new(()),
            tasks,
        });
        provider.spawn_discovery();
        Ok(provider)
    }

    pub(crate) async fn shutdown(&self) {
        {
            let _admission = self.admission.lock().await;
            self.closing.cancel();
            self.tasks.close();
        }
        let _ = tokio::time::timeout(SHUTDOWN_LIMIT, self.tasks.wait()).await;
    }

    pub(crate) async fn suspend_for_restart(&self) {
        self.restarting.cancel();
        self.shutdown().await;
    }

    pub(crate) fn pending_restarts(&self) -> Vec<(String, String)> {
        self.store
            .headers()
            .into_iter()
            .filter_map(|header| header.restart_turn.map(|turn| (header.thread_id, turn)))
            .collect()
    }

    pub(crate) async fn recover_turn(
        self: &Arc<Self>,
        thread_id: String,
        turn_id: &str,
        session_context: String,
        coordination_socket: Option<PathBuf>,
        ready: watch::Receiver<bool>,
    ) -> Result<(), RpcError> {
        let _admission = self.admission.lock().await;
        self.refuse_when_closing()?;
        let record = self.load(&thread_id).await?;
        let Some(turn) = record
            .turns
            .last()
            .filter(|turn| turn.id == turn_id && turn.restart.is_some())
            .cloned()
        else {
            return Ok(());
        };
        if self.active_turn_id(&thread_id).is_some() {
            return Ok(());
        }
        let restart = turn.restart.as_ref().expect("pending restart");
        let session_id = record
            .session_id
            .as_ref()
            .filter(|id| **id == restart.session_id && !id.is_empty())
            .cloned();
        let input = bounded_prefix(&turn.input, MAX_PROMPT_BYTES);
        let image_count = turn.image_count;
        let notice = format!(
            "{RECOVERY_NOTICE} RemoteCoder turn: {turn_id}.\n\nOriginal request ({image_count} attached images, omitted from this continuation):\n{input}"
        );
        let request = TurnRequest {
            thread_id,
            text: String::new(),
            image_count: 0,
            prompt: vec![json!({"type":"text","text":notice})],
            session_context,
            coordination_socket: coordination_socket.filter(|_| restart.job),
            client_id: None,
            model: None,
            effort: None,
        };
        self.launch_turn(record, turn, request, Some((ready, session_id)), |_, _| {})
            .await;
        Ok(())
    }

    pub(crate) fn model_rows(self: &Arc<Self>) -> Vec<Value> {
        let offer = {
            let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
            catalog.offer.clone()
        };
        if offer.is_none() {
            self.spawn_discovery();
        }
        offer
            .map(|offer| {
                let id = wire::model_id(NEON_MODEL);
                json!({
                    "id": id, "model": id, "displayName": offer.display_name,
                    "description": "", "hidden": false,
                    "supportedReasoningEfforts": offer.efforts.iter()
                        .map(|effort| json!({"reasoningEffort": effort, "description": ""}))
                        .collect::<Vec<_>>(),
                    "defaultReasoningEffort": offer.default_effort,
                    "inputModalities": ["text"], "supportsPersonality": false,
                    "additionalSpeedTiers": [], "serviceTiers": [], "isDefault": false,
                    "agentProvider": wire::MODEL_PROVIDER,
                })
            })
            .into_iter()
            .collect()
    }

    pub(crate) fn health(&self) -> Value {
        let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        let status = match catalog.healthy {
            Some(true) => "ok",
            Some(false) => "unavailable",
            None => "unknown",
        };
        let model_available = catalog
            .configuration_seen
            .then_some(catalog.offer.is_some());
        json!({
            "enabled": true,
            "steersRunningTurns": true,
            "status": status,
            "plan": catalog.plan,
            "modelAvailable": model_available,
            "error": catalog.error,
            "quota": self.quota.snapshot(),
        })
    }

    pub(crate) fn request_quota(&self) -> Value {
        self.quota.request();
        self.health()
    }

    pub(crate) fn status_notification(&self) -> Value {
        wire::status_changed(self.health())
    }

    pub(crate) fn owns_thread(&self, thread_id: &str) -> bool {
        self.store.contains(thread_id)
    }

    pub(crate) fn accepts_mcp_call(&self, thread_id: &str, turn_id: &str) -> bool {
        !self.closing.is_cancelled()
            && matches!(
                self.active.lock().expect("Antigravity turns poisoned").get(thread_id),
                Some(Slot::Running(turn)) if turn.turn_id == turn_id && !turn.stop.is_cancelled()
            )
    }

    pub(crate) fn owned_process_session(
        &self,
        process: crate::platform::process::ProcessInstance,
    ) -> Option<(String, String)> {
        if self.closing.is_cancelled() {
            return None;
        }
        let active = self.active.lock().expect("Antigravity turns poisoned");
        active.iter().find_map(|(thread, slot)| match slot {
            Slot::Running(turn) if turn.process == Some(process) && !turn.stop.is_cancelled() => {
                Some((thread.clone(), turn.turn_id.clone()))
            }
            _ => None,
        })
    }

    pub(crate) fn active_turns(&self) -> Vec<ActiveTurnInfo> {
        self.active
            .lock()
            .expect("Antigravity turns poisoned")
            .iter()
            .filter_map(|(thread_id, slot)| match slot {
                Slot::Running(turn) => Some(ActiveTurnInfo {
                    thread_id: thread_id.clone(),
                    turn_id: turn.turn_id.clone(),
                    started_at_ms: turn.started_at_ms,
                    prompt_preview: turn.prompt_preview.clone(),
                }),
                Slot::Starting => None,
            })
            .collect()
    }

    pub(crate) async fn start_thread(&self, params: &Value) -> Result<Value, RpcError> {
        self.refuse_when_closing()?;
        if let Some(model) = string_param(params, "model") {
            self.validate_model(&model)?;
        }
        let effort = match params
            .pointer("/config/model_reasoning_effort")
            .and_then(Value::as_str)
        {
            Some(effort) => self.validate_effort(effort)?,
            None => self.default_effort(),
        };
        let cwd = string_param(params, "cwd")
            .unwrap_or_else(|| self.settings.native_home.to_string_lossy().into_owned());
        if cwd.len() > MAX_CWD_BYTES || !Path::new(&cwd).is_absolute() {
            return Err(invalid("cwd must be a short absolute path"));
        }
        let running = self
            .active
            .lock()
            .expect("Antigravity turns poisoned")
            .len();
        self.store
            .admit_thread(running)
            .map_err(|message| RpcError::new(RpcCode::Capacity, message))?;
        let record = ThreadRecord::new(
            new_thread_id(),
            NEON_MODEL.to_owned(),
            effort.clone(),
            cwd.clone(),
            crate::time::unix_millis().div_euclid(1000),
        );
        let record = self.persist(record).await?;
        Ok(json!({
            "thread": wire::thread(&record.header(), Vec::new()),
            "model": wire::model_id(&record.model),
            "modelProvider": wire::MODEL_PROVIDER,
            "cwd": cwd,
            "reasoningEffort": effort,
        }))
    }

    pub(crate) async fn read_thread(&self, params: &Value) -> Result<Value, RpcError> {
        let record = self.snapshot(thread_param(params)?).await?;
        let turns = if params.get("includeTurns").and_then(Value::as_bool) == Some(true) {
            wire::full_turns(&record)
        } else {
            Vec::new()
        };
        Ok(json!({"thread": wire::thread(&record.header(), turns)}))
    }

    pub(crate) async fn resume_thread(&self, params: &Value) -> Result<Value, RpcError> {
        let record = self.snapshot(thread_param(params)?).await?;
        Ok(json!({
            "thread": wire::thread(&record.header(), Vec::new()),
            "model": wire::model_id(&record.model),
            "modelProvider": wire::MODEL_PROVIDER,
            "cwd": record.cwd,
            "reasoningEffort": record.effort,
        }))
    }

    pub(crate) async fn update_settings(
        &self,
        settings: ConversationSettingsUpdate,
    ) -> Result<Value, RpcError> {
        self.refuse_when_closing()?;
        if !valid_thread_id(&settings.thread_id) {
            return Err(invalid("threadId must name an Antigravity conversation"));
        }
        self.validate_model(&settings.model)?;
        if settings.service_tier.flatten().is_some() {
            return Err(invalid("Gemini 4 Neon has no service tiers"));
        }
        let effort = match settings.effort {
            Some(effort) => self.validate_effort(&effort)?,
            None => self.default_effort(),
        };
        let record = self.store_effort(&settings.thread_id, effort).await?;
        let busy = record.turn_in_progress()
            && self
                .active
                .lock()
                .expect("Antigravity turns poisoned")
                .contains_key(&settings.thread_id);
        Ok(json!({"status": if busy { "nextTurn" } else { "applied" }}))
    }

    pub(crate) async fn rename(&self, thread_id: &str, name: &str) -> Result<(), RpcError> {
        if !valid_thread_id(thread_id) {
            return Err(invalid("threadId must name an Antigravity conversation"));
        }
        let title = bounded_prefix(name.trim(), MAX_TITLE_BYTES).to_owned();
        if title.is_empty() {
            return Err(invalid("thread name must not be empty"));
        }
        let _titles = self.titles.lock().await;
        let store = Arc::clone(&self.store);
        let (id, stored) = (thread_id.to_owned(), title.clone());
        tokio::task::spawn_blocking(move || store.rename(&id, &stored))
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, error.to_string()))?
            .map_err(save_error)?
            .ok_or_else(|| missing_thread(thread_id))?;
        if let Some(Slot::Running(turn)) = self
            .active
            .lock()
            .expect("Antigravity turns poisoned")
            .get(thread_id)
        {
            let mut record = turn.record.lock().expect("Antigravity record poisoned");
            record.title = Some(title.clone());
            record.renamed = true;
        }
        self.emit(wire::name_updated(thread_id, &title)).await;
        Ok(())
    }

    pub(crate) fn list_threads(&self, params: &Value) -> Result<Value, RpcError> {
        #[derive(Default, Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Params {
            limit: Option<usize>,
            cursor: Option<String>,
        }
        #[derive(Serialize, Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct ListCursor {
            updated_at: i64,
            thread_id: String,
        }
        let params: Params = if params.is_null() {
            Params::default()
        } else {
            serde_json::from_value(params.clone()).map_err(|error| invalid(error.to_string()))?
        };
        let after = params
            .cursor
            .as_deref()
            .map(|cursor| serde_json::from_str::<ListCursor>(cursor).map_err(|_| cursor_error()))
            .transpose()?;
        let limit = params.limit.unwrap_or(30).clamp(1, MAX_LIST_LIMIT);
        let headers: Vec<Header> = self
            .store
            .headers()
            .into_iter()
            .filter(|header| {
                after.as_ref().is_none_or(|after| {
                    (header.updated_at, after.thread_id.as_str())
                        < (after.updated_at, header.thread_id.as_str())
                })
            })
            .collect();
        let has_more = headers.len() > limit;
        let page: Vec<&Header> = headers.iter().take(limit).collect();
        let next_cursor = has_more.then(|| page.last()).flatten().map(|header| {
            serde_json::to_string(&ListCursor {
                updated_at: header.updated_at,
                thread_id: header.thread_id.clone(),
            })
            .unwrap_or_default()
        });
        Ok(json!({
            "data": page.iter().map(|header| wire::thread(header, Vec::new())).collect::<Vec<_>>(),
            "nextCursor": next_cursor,
        }))
    }

    pub(crate) async fn items_page(&self, params: ItemsListParams) -> Result<Value, RpcError> {
        #[derive(Serialize, Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Cursor {
            thread_id: String,
            item_id: String,
            include_anchor: bool,
        }
        let record = self.snapshot(&params.thread_id).await?;
        let entries = wire::item_entries(&record, params.turn_id.as_deref());
        let anchor = params
            .cursor
            .as_deref()
            .map(|cursor| {
                let parsed = serde_json::from_str::<Cursor>(cursor)
                    .ok()
                    .filter(|parsed| parsed.thread_id == params.thread_id)
                    .ok_or_else(cursor_error)?;
                entries
                    .iter()
                    .position(|entry| entry.id == parsed.item_id)
                    .map(|position| (position, parsed.include_anchor))
                    .ok_or_else(cursor_error)
            })
            .transpose()?;
        let page = paginate(
            0..entries.len(),
            anchor,
            params.limit,
            params.sort_direction.unwrap_or(SortDirection::Asc),
        );
        let cursor_for = |position: usize, include_anchor: bool| {
            serde_json::to_string(&Cursor {
                thread_id: params.thread_id.clone(),
                item_id: entries[position].id.clone(),
                include_anchor,
            })
            .unwrap_or_default()
        };
        let backwards = page
            .selected
            .first()
            .map(|position| cursor_for(*position, true));
        let next = page
            .has_more
            .then(|| {
                page.selected
                    .last()
                    .map(|position| cursor_for(*position, false))
            })
            .flatten();
        Ok(json!({
            "data": page.selected.iter().map(|position| entries[*position].value.clone()).collect::<Vec<_>>(),
            "nextCursor": next,
            "backwardsCursor": backwards,
        }))
    }

    pub(crate) async fn turns_page(&self, params: TurnsListParams) -> Result<Value, RpcError> {
        #[derive(Serialize, Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Cursor {
            turn_id: String,
            include_anchor: bool,
        }
        let record = self.snapshot(&params.thread_id).await?;
        let anchor = params
            .cursor
            .as_deref()
            .map(|cursor| {
                let parsed = serde_json::from_str::<Cursor>(cursor).map_err(|_| cursor_error())?;
                record
                    .turns
                    .iter()
                    .position(|turn| turn.id == parsed.turn_id)
                    .map(|position| (position, parsed.include_anchor))
                    .ok_or_else(cursor_error)
            })
            .transpose()?;
        let page = paginate(
            0..record.turns.len(),
            anchor,
            params.limit,
            params.sort_direction.unwrap_or(SortDirection::Desc),
        );
        let cursor_for = |position: usize, include_anchor: bool| {
            serde_json::to_string(&Cursor {
                turn_id: record.turns[position].id.clone(),
                include_anchor,
            })
            .unwrap_or_default()
        };
        let backwards = page
            .selected
            .first()
            .map(|position| cursor_for(*position, true));
        let next = page
            .has_more
            .then(|| {
                page.selected
                    .last()
                    .map(|position| cursor_for(*position, false))
            })
            .flatten();
        let view = params.items_view.unwrap_or(ItemsView::Summary);
        let data: Vec<Value> = page
            .selected
            .iter()
            .map(|position| {
                let turn = &record.turns[*position];
                let (items, name) = match view {
                    ItemsView::NotLoaded => (Vec::new(), "notLoaded"),
                    ItemsView::Summary => (wire::turn_items(turn), "summary"),
                    ItemsView::Full => (wire::turn_items(turn), "full"),
                };
                wire::turn(turn, items, name)
            })
            .collect();
        Ok(json!({"data": data, "nextCursor": next, "backwardsCursor": backwards}))
    }

    pub(crate) async fn start_turn(
        self: &Arc<Self>,
        request: TurnRequest,
        on_admitted: impl FnOnce(&str, &str) + Send,
    ) -> Result<Value, RpcError> {
        let turn = self
            .begin_turn(request, on_admitted)
            .await
            .map_err(Refusal::into_error)?;
        Ok(
            json!({"turn": {"id": turn.id, "items": [], "itemsView": "full", "status": "inProgress"}}),
        )
    }

    async fn begin_turn(
        self: &Arc<Self>,
        request: TurnRequest,
        on_admitted: impl FnOnce(&str, &str) + Send,
    ) -> Result<TurnRecord, Refusal> {
        let _admission = self.admission.lock().await;
        self.refuse_when_closing().map_err(Refusal::Retry)?;
        if let Some(model) = &request.model {
            self.validate_model(model).map_err(Refusal::Final)?;
        }
        let effort = request
            .effort
            .as_deref()
            .map(|effort| self.validate_effort(effort))
            .transpose()
            .map_err(Refusal::Final)?;
        {
            let mut active = self.active.lock().expect("Antigravity turns poisoned");
            if active.contains_key(&request.thread_id) {
                return Err(Refusal::Retry(RpcError::new(
                    RpcCode::Conflict,
                    "Wait for this conversation's running response",
                )));
            }
            if active.len() >= MAX_ACTIVE_TURNS {
                return Err(Refusal::Retry(RpcError::new(
                    RpcCode::Capacity,
                    format!("At most {MAX_ACTIVE_TURNS} Antigravity responses may run at once"),
                )));
            }
            active.insert(request.thread_id.clone(), Slot::Starting);
        }
        let prepared = self.prepare_turn(&request, effort).await;
        let (record, turn) = match prepared {
            Ok(prepared) => prepared,
            Err(error) => {
                self.active
                    .lock()
                    .expect("Antigravity turns poisoned")
                    .remove(&request.thread_id);
                return Err(Refusal::Final(error));
            }
        };
        self.launch_turn(record, turn.clone(), request, None, on_admitted)
            .await;
        Ok(turn)
    }

    async fn launch_turn(
        self: &Arc<Self>,
        record: ThreadRecord,
        turn: TurnRecord,
        request: TurnRequest,
        recovery: Option<(watch::Receiver<bool>, Option<String>)>,
        on_admitted: impl FnOnce(&str, &str) + Send,
    ) {
        let (recovery_ready, session_id) = match recovery {
            Some((ready, session_id)) => (Some(ready), session_id),
            None => (None, record.session_id.clone()),
        };
        let recovery_requires_job_route = turn.restart.as_ref().is_some_and(|restart| restart.job);
        let stop = CancellationToken::new();
        let (finished, finished_rx) = watch::channel(false);
        let (steer, steers) = mpsc::channel(8);
        let context = TurnContext {
            thread_id: request.thread_id.clone(),
            turn_id: turn.id.clone(),
            prompt: request.prompt,
            session_context: request.session_context,
            coordination_socket: request.coordination_socket,
            cwd: if record.cwd.is_empty() {
                self.settings.native_home.clone()
            } else {
                PathBuf::from(&record.cwd)
            },
            model: record.model.clone(),
            effort: record.effort.clone(),
            session_id,
            record: Arc::new(Mutex::new(record)),
            stop: stop.clone(),
            finished,
            recovery_ready,
            recovery_requires_job_route,
        };
        self.active
            .lock()
            .expect("Antigravity turns poisoned")
            .insert(
                context.thread_id.clone(),
                Slot::Running(ActiveTurn {
                    turn_id: turn.id.clone(),
                    process: None,
                    steer,
                    started_at_ms: turn.started_at_ms,
                    prompt_preview: crate::prompt_summary::prompt_summary(&turn.input).to_string(),
                    stop,
                    record: Arc::clone(&context.record),
                    finished: finished_rx,
                }),
            );
        let thread_id = context.thread_id.clone();
        on_admitted(&thread_id, &turn.id);
        self.emit(wire::turn_started(&thread_id, &turn)).await;
        if context.recovery_ready.is_none() {
            let user_item = wire::user_item(&turn);
            self.emit(wire::item_started(
                &thread_id,
                &turn.id,
                user_item.clone(),
                turn.started_at_ms,
            ))
            .await;
            self.emit(wire::item_completed(
                &thread_id,
                &turn.id,
                user_item,
                turn.started_at_ms,
            ))
            .await;
        }
        let _ = self.events.send(AntigravityEvent::ActiveTurnsChanged).await;
        let provider = Arc::clone(self);
        self.tasks.spawn(async move {
            let outcome = provider.drive(&context, steers).await;
            provider.finish(&context, outcome).await;
        });
    }

    async fn prepare_turn(
        &self,
        request: &TurnRequest,
        effort: Option<String>,
    ) -> Result<(ThreadRecord, TurnRecord), RpcError> {
        let mut record = self.load(&request.thread_id).await?;
        let cwd = if record.cwd.is_empty() {
            &self.settings.native_home
        } else {
            Path::new(&record.cwd)
        };
        if !tokio::fs::metadata(cwd)
            .await
            .is_ok_and(|metadata| metadata.is_dir())
        {
            return Err(invalid(format!(
                "The Antigravity working directory {} is unavailable. Restore the directory to continue this conversation.",
                cwd.display()
            )));
        }
        let running = self
            .active
            .lock()
            .expect("Antigravity turns poisoned")
            .len();
        let store = Arc::clone(&self.store);
        let text = request.text.clone();
        let mut record = tokio::task::spawn_blocking(move || {
            store
                .admit_turn(&mut record, &text, running)
                .map_err(|message| RpcError::new(RpcCode::Capacity, message))?;
            Ok::<_, RpcError>(record)
        })
        .await
        .map_err(|error| invalid(format!("Antigravity history admission failed: {error}")))??;
        let now_ms = crate::time::unix_millis();
        let turn = TurnRecord {
            id: crate::ids::new_session_uuid(),
            user_item_id: crate::ids::new_session_uuid(),
            agent_item_id: crate::ids::new_session_uuid(),
            client_id: request.client_id.clone(),
            input: request.text.clone(),
            image_count: request.image_count,
            reply: String::new(),
            status: TurnStatus::InProgress,
            error: None,
            started_at_ms: now_ms,
            completed_at_ms: None,
            steps: Vec::new(),
            restart: None,
        };
        record.turns.push(turn.clone());
        record.updated_at = now_ms.div_euclid(1000);
        let record = self.persist_turn(record, effort).await?;
        Ok((record, turn))
    }

    async fn stop_pending_restart(&self, thread_id: &str, turn_id: &str) -> Result<bool, RpcError> {
        let mut record = self.load(thread_id).await?;
        let Some(turn) = record
            .turn_mut(turn_id)
            .filter(|turn| turn.restart.is_some())
        else {
            return Ok(false);
        };
        turn.restart = None;
        turn.status = TurnStatus::Interrupted;
        turn.completed_at_ms = Some(crate::time::unix_millis());
        self.persist(record).await?;
        Ok(true)
    }

    pub(crate) async fn interrupt(&self, thread_id: &str, turn_id: &str) -> Result<(), RpcError> {
        let admission = self.admission.lock().await;
        let running = {
            let active = self.active.lock().expect("Antigravity turns poisoned");
            match active.get(thread_id) {
                Some(Slot::Running(turn)) if turn.turn_id == turn_id => {
                    Some((turn.stop.clone(), turn.finished.clone()))
                }
                _ => None,
            }
        };
        let Some((stop, mut finished)) = running else {
            if self.stop_pending_restart(thread_id, turn_id).await? {
                return Ok(());
            }
            return Err(RpcError::turn_not_running(
                "This Antigravity response is not running",
                thread_id,
                Some(turn_id),
            ));
        };
        stop.cancel();
        drop(admission);
        let _ = tokio::time::timeout(
            CANCEL_LIMIT + Duration::from_secs(5),
            finished.wait_for(|done| *done),
        )
        .await;
        Ok(())
    }

    pub(crate) async fn steer(&self, turn_id: &str, input: TurnRequest) -> Result<Value, RpcError> {
        self.refuse_when_closing()?;
        let not_running = || steer_turn_not_running(&input.thread_id, turn_id);
        let route = {
            let active = self.active.lock().expect("Antigravity turns poisoned");
            match active.get(&input.thread_id) {
                Some(Slot::Running(turn))
                    if turn.turn_id == turn_id && !turn.stop.is_cancelled() =>
                {
                    turn.steer.clone()
                }
                _ => return Err(not_running()),
            }
        };
        let (result, response) = oneshot::channel();
        let rejection = not_running();
        route
            .try_send(SteerRequest { input, result })
            .map_err(|error| {
                if matches!(error, mpsc::error::TrySendError::Closed(_)) {
                    rejection.clone()
                } else {
                    RpcError::new(
                        RpcCode::Capacity,
                        "Antigravity already has too many messages waiting to steer this turn",
                    )
                }
            })?;
        response.await.map_err(|_| {
            RpcError::new(
                RpcCode::Unavailable,
                "Antigravity steer delivery could not be confirmed",
            )
            .with_data(RpcData::Kind(ErrorKind::InputDeliveryUncertain))
        })?
    }

    fn active_turn_id(&self, thread_id: &str) -> Option<String> {
        let active = self.active.lock().expect("Antigravity turns poisoned");
        match active.get(thread_id) {
            Some(Slot::Running(turn)) if !turn.stop.is_cancelled() => Some(turn.turn_id.clone()),
            _ => None,
        }
    }

    async fn dispatch_steer(
        &self,
        context: &TurnContext,
        process: &AcpProcess,
        session_id: &str,
        request: TurnRequest,
    ) -> Result<Option<PendingResponse>, RpcError> {
        let steer = StepKind::Steer {
            input: request.text,
            image_count: request.image_count,
            client_id: request.client_id,
        };
        {
            let mut record = context.record.lock().expect("Antigravity record poisoned");
            let turn = record.turn_mut(&context.turn_id).expect("active turn");
            if let StepKind::Steer { client_id: Some(wanted), input, image_count } = &steer
                && let Some(StepKind::Steer { input: saved_input, image_count: saved_images, .. }) =
                    turn.steps.iter().map(|step| &step.kind).find(|kind|
                        matches!(kind, StepKind::Steer { client_id: Some(saved), .. } if saved == wanted))
            {
                return if input == saved_input && image_count == saved_images {
                    Ok(None)
                } else {
                    Err(RpcError::new(RpcCode::Conflict,
                        "the steer identity already names a different input"))
                };
            }
            let size =
                |kind: &StepKind| serde_json::to_vec(kind).expect("serializable steer").len();
            let retained = turn
                .steps
                .iter()
                .filter(|step| matches!(step.kind, StepKind::Steer { .. }))
                .map(|step| size(&step.kind))
                .sum::<usize>();
            if !turn.has_room_for_activity() || retained + size(&steer) > MAX_STEER_BYTES {
                return Err(RpcError::new(
                    RpcCode::Capacity,
                    "The Antigravity turn has reached its steering history limit",
                ));
            }
        }
        let pending = process
            .call(
                "session/prompt",
                json!({"sessionId":session_id,"prompt":request.prompt}),
            )
            .await
            .map_err(|error| RpcError::new(RpcCode::Unavailable, error.describe()))?;
        let (record, notifications) = {
            let mut record = context.record.lock().expect("Antigravity record poisoned");
            let turn = record.turn_mut(&context.turn_id).expect("active turn");
            let notifications =
                timeline::steer(&context.thread_id, turn, steer, crate::time::unix_millis());
            (record.clone(), notifications)
        };
        if let Err(error) = self.persist(record).await {
            tracing::warn!(error = %error.message, "Antigravity accepted a steer whose transcript was not persisted");
        }
        for notification in notifications {
            self.emit(notification).await;
        }
        Ok(Some(pending))
    }

    async fn drive(
        &self,
        context: &TurnContext,
        mut steers: mpsc::Receiver<SteerRequest>,
    ) -> Outcome {
        let outcome = self.drive_turn(context, &mut steers).await;
        steers.close();
        while let Ok(request) = steers.try_recv() {
            let _ = request.result.send(Err(steer_turn_not_running(
                &context.thread_id,
                &context.turn_id,
            )));
        }
        outcome
    }

    async fn drive_turn(
        &self,
        context: &TurnContext,
        steers: &mut mpsc::Receiver<SteerRequest>,
    ) -> Outcome {
        if let Some(mut ready) = context.recovery_ready.clone() {
            if context.session_id.is_none() {
                return Outcome::Interrupted(Some(
                    "Restart recovery could not prove the native Antigravity session".into(),
                ));
            }
            if context.recovery_requires_job_route && context.coordination_socket.is_none() {
                return Outcome::Interrupted(Some(
                    "Restart recovery could not restore the Antigravity job coordinator".into(),
                ));
            }
            tokio::select! {
                biased;
                () = context.stop.cancelled() => return Outcome::Interrupted(None),
                () = self.closing.cancelled() => return self.shutdown_outcome(),
                result = ready.wait_for(|ready| *ready) => {
                    if result.is_err() { return Outcome::Interrupted(Some("Gateway listener closed before Antigravity recovery".into())); }
                }
            }
        }
        let opened = tokio::select! {
            biased;
            () = context.stop.cancelled() => return Outcome::Interrupted(None),
            () = self.closing.cancelled() => return self.shutdown_outcome(),
            opened = self.open(context) => opened,
        };
        let OpenSession {
            process,
            mut events,
            session_id,
            token: _token,
        } = match opened {
            Ok(session) => session,
            Err(message) if context.recovery_ready.is_some() => {
                return Outcome::Interrupted(Some(format!(
                    "Restart recovery could not resume the native Antigravity session: {message}"
                )));
            }
            Err(message) => return Outcome::Failed(message),
        };
        if context.stop.is_cancelled() {
            process.shutdown().await;
            return Outcome::Interrupted(None);
        }
        if self.closing.is_cancelled() {
            process.shutdown().await;
            return self.shutdown_outcome();
        }
        if context.recovery_ready.is_some() {
            let record = {
                let mut record = context.record.lock().expect("Antigravity record poisoned");
                record
                    .turn_mut(&context.turn_id)
                    .expect("recovery owns the turn")
                    .restart = None;
                record.clone()
            };
            if let Err(error) = self.persist(record).await {
                process.shutdown().await;
                return Outcome::Interrupted(Some(format!(
                    "Restart recovery could not claim the turn: {}",
                    error.message
                )));
            }
        }
        let prompt = process
            .call(
                "session/prompt",
                json!({"sessionId": session_id, "prompt": context.prompt}),
            )
            .await;
        let prompt = match prompt {
            Ok(prompt) => prompt,
            Err(error) => {
                process.shutdown().await;
                return Outcome::Interrupted(Some(error.describe()));
            }
        };
        let mut responses = FuturesUnordered::new();
        responses.push(prompt_result(0, prompt));
        let mut latest = 0;
        let mut latest_result = None;
        let mut state = StreamState::default();
        let mut cancel_deadline: Option<Instant> = None;
        let mut restarting = false;
        let result = loop {
            tokio::select! {
                biased;
                Some((sequence, result)) = responses.next() => {
                    if sequence == latest { latest_result = Some(result); }
                    if responses.is_empty() { break latest_result; }
                }
                () = context.stop.cancelled(), if cancel_deadline.is_none() => {
                    let _ = process.notify("session/cancel", json!({"sessionId": session_id})).await;
                    cancel_deadline = Some(Instant::now() + CANCEL_LIMIT);
                }
                () = self.closing.cancelled(), if cancel_deadline.is_none() => {
                    restarting = true;
                    let _ = process.notify("session/cancel", json!({"sessionId": session_id})).await;
                    cancel_deadline = Some(Instant::now() + RESTART_CANCEL_LIMIT);
                }
                () = sleep_until(cancel_deadline), if cancel_deadline.is_some() => break None,
                Some(request) = steers.recv(), if cancel_deadline.is_none() => {
                    if responses.len() >= 8 {
                        let _ = request.result.send(Err(RpcError::new(RpcCode::Capacity,
                            "Antigravity already has too many messages steering this turn")));
                        continue;
                    }
                    if context.stop.is_cancelled() || self.closing.is_cancelled() {
                        let _ = request.result.send(Err(RpcError::draining()));
                        continue;
                    }
                    match self.dispatch_steer(context, &process, &session_id, request.input).await {
                        Ok(pending) => {
                            if let Some(pending) = pending {
                                latest += 1;
                                responses.push(prompt_result(latest, pending));
                            }
                            let _ = request.result.send(Ok(json!({"turnId": context.turn_id})));
                        }
                        Err(error) => { let _ = request.result.send(Err(error)); }
                    }
                }
                Some(event) = events.recv() => {
                    self.apply(context, &session_id, event, &mut state).await;
                    if state.overflowed && cancel_deadline.is_none() {
                        let _ = process.notify("session/cancel", json!({"sessionId": session_id})).await;
                        cancel_deadline = Some(Instant::now() + CANCEL_LIMIT);
                    }
                }
            }
        };
        while let Ok(event) = events.try_recv() {
            self.apply(context, &session_id, event, &mut state).await;
        }
        process.shutdown().await;
        if state.overflowed {
            return Outcome::Failed(REPLY_TOO_LONG.to_owned());
        }
        match result {
            None | Some(Err(AcpError::Closed(_))) if restarting && !context.stop.is_cancelled() => {
                self.shutdown_outcome()
            }
            None => Outcome::Interrupted(None),
            Some(Ok(value)) => match value.get("stopReason").and_then(Value::as_str) {
                Some("end_turn") => Outcome::Completed,
                Some("cancelled") if restarting && !context.stop.is_cancelled() => {
                    self.shutdown_outcome()
                }
                Some("cancelled") => Outcome::Interrupted(None),
                Some(reason) => Outcome::Failed(format!("Gemini stopped the response ({reason})")),
                None => Outcome::Failed("Antigravity returned no stop reason".to_owned()),
            },
            Some(Err(AcpError::Rpc { message })) => Outcome::Failed(message),
            Some(Err(error)) => Outcome::Interrupted(Some(error.describe())),
        }
    }

    fn shutdown_outcome(&self) -> Outcome {
        if self.restarting.is_cancelled() {
            Outcome::Suspended
        } else {
            Outcome::Interrupted(Some(INTERRUPTED_BY_STOP.into()))
        }
    }

    async fn profile_prompt(&self) -> Result<Option<String>, String> {
        const MAX_BYTES: u64 = 256 << 10;
        let path = self
            .settings
            .profile_dir
            .join("config/remotecoder-system-prompt.md");
        let file = match tokio::fs::File::open(&path).await {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => {
                return Err(format!(
                    "Cannot open Antigravity prompt {}: {error}",
                    path.display()
                ));
            }
        };
        let mut prompt = String::new();
        file.take(MAX_BYTES + 1)
            .read_to_string(&mut prompt)
            .await
            .map_err(|error| {
                format!("Cannot read Antigravity prompt {}: {error}", path.display())
            })?;
        if prompt.len() as u64 > MAX_BYTES || prompt.trim().is_empty() {
            return Err(format!(
                "Antigravity prompt {} is empty or exceeds {MAX_BYTES} bytes",
                path.display()
            ));
        }
        Ok(Some(prompt))
    }

    async fn open(&self, context: &TurnContext) -> Result<OpenSession, String> {
        let cwd = &context.cwd;
        let (process, events) = AcpProcess::spawn(
            &self.settings,
            &self.account,
            cwd,
            context.coordination_socket.as_deref(),
        )
        .map_err(|error| format!("Antigravity could not start in {}: {error}", cwd.display()))?;
        if let Some(Slot::Running(turn)) = self
            .active
            .lock()
            .expect("Antigravity turns poisoned")
            .get_mut(&context.thread_id)
            && turn.turn_id == context.turn_id
        {
            turn.process = process.process_identity();
        }
        let initialized = initialize(&process).await?;
        let token = self
            .mcp_tokens
            .antigravity_lease(&context.thread_id, &context.turn_id);
        let mut params = json!({
            "cwd": cwd,
            "mcpServers": [{
                "type": "http",
                "name": crate::agents::tools::NAMESPACE,
                "url": self.settings.mcp_endpoint,
                "headers": [{"name": "Authorization", "value": format!("Bearer {}", token.value())}],
            }],
        });
        let profile_prompt = self.profile_prompt().await?;
        if initialized
            .pointer("/agentCapabilities/_meta/antigravity/systemPrompt/append")
            .and_then(Value::as_bool)
            == Some(true)
        {
            let append = match profile_prompt {
                Some(prompt) => format!("{prompt}\n\n{}", context.session_context),
                None => context.session_context.clone(),
            };
            params["_meta"]["antigravity"]["systemPrompt"]["append"] = json!(append);
        } else {
            let _ = self
                .events
                .send(AntigravityEvent::SessionContextUnavailable {
                    thread_id: context.thread_id.clone(),
                })
                .await;
            if profile_prompt.is_some() {
                return Err("Antigravity does not advertise systemPrompt.append for the configured RemoteCoder prompt".into());
            }
        }
        let (session_id, result) = match &context.session_id {
            Some(session_id) => {
                params["sessionId"] = json!(session_id);
                let result = call(&process, "session/resume", params, SESSION_LIMIT).await?;
                if result.get("sessionId").is_some_and(|id| id != session_id) {
                    return Err("Antigravity returned a different native session".into());
                }
                (session_id.clone(), result)
            }
            None => {
                let result = call(&process, "session/new", params, SESSION_LIMIT).await?;
                let session_id = result
                    .get("sessionId")
                    .and_then(Value::as_str)
                    .ok_or("Antigravity did not return a session")?
                    .to_owned();
                self.remember_session(context, &session_id).await?;
                (session_id, result)
            }
        };
        self.observe_session(&result);
        let config = result.get("configOptions").cloned().unwrap_or(Value::Null);
        let config = self
            .confirm(&process, &session_id, config, "model", &context.model)
            .await?;
        self.confirm(
            &process,
            &session_id,
            config,
            "thought_level",
            &context.effort,
        )
        .await?;
        Ok(OpenSession {
            process,
            events,
            session_id,
            token,
        })
    }

    async fn confirm(
        &self,
        process: &AcpProcess,
        session_id: &str,
        config: Value,
        option: &str,
        wanted: &str,
    ) -> Result<Value, String> {
        if current_value(&config, option) == Some(wanted) {
            return Ok(config);
        }
        let result = call(
            process,
            "session/set_config_option",
            json!({"sessionId": session_id, "configId": option, "value": wanted}),
            CONFIG_LIMIT,
        )
        .await?;
        let updated = result.get("configOptions").cloned().unwrap_or(Value::Null);
        self.observe_config(&updated);
        match current_value(&updated, option) {
            Some(value) if value == wanted => Ok(updated),
            Some(value) => Err(format!("Antigravity selected {value} instead of {wanted}")),
            None => Err(format!("Antigravity did not confirm {option} {wanted}")),
        }
    }

    async fn remember_session(
        &self,
        context: &TurnContext,
        session_id: &str,
    ) -> Result<(), String> {
        let record = {
            let mut record = context.record.lock().expect("Antigravity record poisoned");
            record.session_id = Some(session_id.to_owned());
            record.clone()
        };
        self.persist(record)
            .await
            .map(|_| ())
            .map_err(|error| error.message)
    }

    fn mcp_tool(context: &TurnContext, update: &Value) -> Option<(String, String)> {
        let call_id = update["toolCallId"].as_str()?;
        let mut record = context.record.lock().expect("Antigravity record poisoned");
        let turn = record.turn_mut(&context.turn_id)?;
        if let Some(index) = turn.step_by_call(call_id) {
            return match turn.steps[index]
                .tool_details
                .as_deref()?
                .projection
                .as_ref()?
            {
                ToolProjection::Mcp { server, tool } => Some((server.clone(), tool.clone())),
                _ => None,
            };
        }
        let (server, tool) = timeline::mcp_name(update["name"].as_str()?)?;
        Some((server.into(), tool.into()))
    }

    async fn apply(
        &self,
        context: &TurnContext,
        session_id: &str,
        event: AcpEvent,
        state: &mut StreamState,
    ) {
        if event.session_id != session_id {
            return;
        }
        let mut update = event.update;
        self.quota.activity();
        let text = || {
            update
                .get("content")
                .filter(|content| content.get("type").and_then(Value::as_str) == Some("text"))
                .and_then(|content| content.get("text"))
                .and_then(Value::as_str)
                .filter(|text| !text.is_empty())
        };
        match update.get("sessionUpdate").and_then(Value::as_str) {
            Some("agent_message_chunk") => {
                let Some(text) = text() else {
                    return;
                };
                if state.overflowed {
                    return;
                }
                let mut fits = true;
                self.update_turn(context, |turn, now_ms| {
                    fits = turn.reply.len() + text.len() <= MAX_REPLY_BYTES;
                    if !fits {
                        return Vec::new();
                    }
                    timeline::message_chunk(&context.thread_id, turn, text, now_ms)
                })
                .await;
                state.overflowed = !fits;
            }
            Some("agent_thought_chunk") => {
                if let Some(text) = text() {
                    self.update_turn(context, |turn, now_ms| {
                        timeline::thought_chunk(&context.thread_id, turn, text, now_ms)
                    })
                    .await;
                }
            }
            Some("tool_call" | "tool_call_update") => {
                let seen = timeline::seen_images(&update, self.tool_media.as_ref()).await;
                let mut result = match Self::mcp_tool(context, &update) {
                    Some((server, tool)) => {
                        timeline::take_mcp_result(
                            &mut update,
                            self.tool_media.as_ref(),
                            &server,
                            &tool,
                        )
                        .await
                    }
                    None => timeline::ToolResult::default(),
                };
                result.add_media(seen);
                self.update_turn(context, |turn, now_ms| {
                    timeline::tool_update(
                        &context.thread_id,
                        &context.cwd,
                        turn,
                        &update,
                        result,
                        now_ms,
                    )
                })
                .await;
            }
            Some("usage_update") => {
                let count = |key: &str| update.get(key).and_then(Value::as_u64);
                if let (Some(used), Some(size)) = (count("used"), count("size"))
                    && size > 0
                {
                    self.emit(wire::context_usage(
                        &context.thread_id,
                        &context.turn_id,
                        used,
                        size,
                    ))
                    .await;
                }
            }
            Some("session_info_update") => {
                let Some(title) = update
                    .get("title")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|title| !title.is_empty())
                    .map(|title| bounded_prefix(title, MAX_TITLE_BYTES))
                else {
                    return;
                };
                let _titles = self.titles.lock().await;
                let snapshot = {
                    let mut record = context.record.lock().expect("Antigravity record poisoned");
                    if record.renamed {
                        return;
                    }
                    record.title = Some(title.to_owned());
                    record.clone()
                };
                match self.persist(snapshot).await {
                    Ok(saved) if saved.renamed => {
                        let mut record =
                            context.record.lock().expect("Antigravity record poisoned");
                        record.title = saved.title;
                        record.renamed = true;
                    }
                    Ok(_) => {
                        self.emit(wire::name_updated(&context.thread_id, title))
                            .await;
                    }
                    Err(_) => {}
                }
            }
            _ => {
                self.observe_update(&update);
            }
        }
    }

    async fn update_turn(
        &self,
        context: &TurnContext,
        change: impl FnOnce(&mut TurnRecord, i64) -> Vec<Value>,
    ) {
        let notifications = {
            let mut record = context.record.lock().expect("Antigravity record poisoned");
            let Some(turn) = record.turn_mut(&context.turn_id) else {
                return;
            };
            change(turn, crate::time::unix_millis())
        };
        for notification in notifications {
            self.emit(notification).await;
        }
    }

    async fn finish(&self, context: &TurnContext, outcome: Outcome) {
        let now_ms = crate::time::unix_millis();
        let (record, mut turn, closed) = {
            let mut record = context
                .record
                .lock()
                .expect("Antigravity record poisoned")
                .clone();
            record.updated_at = now_ms.div_euclid(1000);
            let session_id = record.session_id.clone();
            let Some(turn) = record.turn_mut(&context.turn_id) else {
                return;
            };
            let suspended = !context.stop.is_cancelled() && matches!(outcome, Outcome::Suspended);
            turn.restart = if suspended {
                session_id.map(|session_id| RestartTurn {
                    session_id,
                    job: context.coordination_socket.is_some(),
                })
            } else {
                None
            };
            (turn.status, turn.error) = match outcome {
                Outcome::Completed => (TurnStatus::Completed, None),
                Outcome::Suspended if turn.restart.is_some() => (TurnStatus::InProgress, None),
                Outcome::Suspended if context.stop.is_cancelled() => (TurnStatus::Interrupted, None),
                Outcome::Suspended => (TurnStatus::Interrupted, Some("Restart interrupted the turn before Antigravity returned a native session ID".into())),
                Outcome::Interrupted(reason) => (TurnStatus::Interrupted, reason),
                Outcome::Failed(message) => (TurnStatus::Failed, Some(message)),
            };
            if turn.restart.is_none() {
                turn.completed_at_ms = Some(now_ms);
            }
            let closed = timeline::close_all(&context.thread_id, turn, now_ms);
            let turn = turn.clone();
            (record, turn, closed)
        };
        if let Err(error) = self.persist(record).await {
            tracing::warn!(
                error = error.message.as_str(),
                "saving the finished Antigravity turn failed"
            );
            turn.status = TurnStatus::Failed;
            turn.restart = None;
            turn.error = Some(format!("{UNSAVED_ENDING}: {}", error.message));
        }
        self.active
            .lock()
            .expect("Antigravity turns poisoned")
            .remove(&context.thread_id);
        for notification in closed {
            self.emit(notification).await;
        }
        if turn.restart.is_none() {
            self.emit(wire::turn_completed(&context.thread_id, &turn))
                .await;
            if !self.restarting.is_cancelled() || turn.status != TurnStatus::Interrupted {
                let latest_message = turn
                    .steps
                    .iter()
                    .enumerate()
                    .rev()
                    .find(|(_, step)| matches!(step.kind, super::store::StepKind::Message { .. }))
                    .map(|(index, _)| turn.message_text(index).to_owned());
                let _ = self
                    .events
                    .send(AntigravityEvent::CompletionAlert {
                        thread_id: context.thread_id.clone(),
                        turn_id: turn.id.clone(),
                        status: turn.status.wire(),
                        prompt: crate::prompt_summary::prompt_summary(&turn.input).into(),
                        reply: latest_message,
                        cwd: context.cwd.to_string_lossy().into(),
                    })
                    .await;
            }
        }
        let _ = context.finished.send(true);
        let _ = self.events.send(AntigravityEvent::ActiveTurnsChanged).await;
    }

    fn spawn_discovery(self: &Arc<Self>) {
        {
            let mut catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
            let backoff = DISCOVERY_RETRY * 2u32.pow(catalog.discovery_attempts.saturating_sub(1));
            if catalog.discovering
                || catalog.discovery_attempts >= DISCOVERY_ATTEMPTS
                || catalog
                    .discovered_at
                    .is_some_and(|at| at.elapsed() < backoff)
                || self.closing.is_cancelled()
            {
                return;
            }
            catalog.discovering = true;
            catalog.discovery_attempts += 1;
        }
        let provider = Arc::clone(self);
        self.tasks.spawn(async move {
            let result = tokio::select! {
                result = provider.discover() => result,
                () = provider.closing.cancelled() => Err("RemoteCoder is stopping".to_owned()),
            };
            let mut catalog = provider
                .catalog
                .lock()
                .expect("Antigravity catalog poisoned");
            catalog.discovering = false;
            catalog.discovered_at = Some(Instant::now());
            match result {
                Ok(()) => provider.quota.request_once(),
                Err(error) => {
                    catalog.healthy = Some(false);
                    catalog.error = Some(error);
                }
            }
        });
    }

    async fn discover(&self) -> Result<(), String> {
        let cwd = &self.settings.state_dir;
        let (process, _events) = AcpProcess::spawn(&self.settings, &self.account, cwd, None)
            .map_err(|error| format!("Antigravity could not start: {error}"))?;
        initialize(&process).await?;
        let path = self.settings.discovery_session_path();
        let saved = tokio::task::spawn_blocking({
            let path = path.clone();
            move || discovery_session(&path)
        })
        .await
        .map_err(|error| error.to_string())?;
        let resumed = match &saved {
            Some(session_id) => call(
                &process,
                "session/resume",
                json!({"sessionId": session_id, "cwd": cwd, "mcpServers": []}),
                SESSION_LIMIT,
            )
            .await
            .ok()
            .map(|result| (session_id.clone(), result)),
            None => None,
        };
        let (session_id, result) = match resumed {
            Some(resumed) => resumed,
            None => {
                let result = call(
                    &process,
                    "session/new",
                    json!({"cwd": cwd, "mcpServers": []}),
                    SESSION_LIMIT,
                )
                .await?;
                let session_id = result
                    .get("sessionId")
                    .and_then(Value::as_str)
                    .ok_or("Antigravity did not return a session")?
                    .to_owned();
                let id = session_id.clone();
                tokio::task::spawn_blocking(move || {
                    crate::storage::private_state::replace(&path, id.as_bytes())
                })
                .await
                .map_err(|error| error.to_string())?
                .map_err(|error| {
                    format!("saving Antigravity's discovery session failed: {error:#}")
                })?;
                (session_id, result)
            }
        };
        self.observe_session(&result);
        if let Ok(pending) = process
            .call("session/close", json!({"sessionId": session_id}))
            .await
        {
            let _ = pending.within(Duration::from_secs(5)).await;
        }
        process.shutdown().await;
        Ok(())
    }

    fn observe_session(&self, result: &Value) {
        if let Some(config) = result.get("configOptions") {
            self.observe_config(config);
        }
        let mut catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        catalog.healthy = Some(true);
        catalog.error = None;
        if let Some(plan) = result
            .pointer("/_meta/antigravity/tier/name")
            .and_then(Value::as_str)
        {
            catalog.plan = Some(plan.to_owned());
        }
    }

    fn observe_update(&self, update: &Value) {
        if update.get("sessionUpdate").and_then(Value::as_str) == Some("config_option_update")
            && let Some(config) = update.get("configOptions")
        {
            self.observe_config(config);
        }
    }

    fn observe_config(&self, config: &Value) {
        let Some(options) = config.as_array() else {
            return;
        };
        let option = |id: &str| {
            options
                .iter()
                .find(|option| option.get("id").and_then(Value::as_str) == Some(id))
        };
        let Some(model) = option("model") else {
            return;
        };
        let neon = model
            .get("options")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .find(|choice| choice.get("value").and_then(Value::as_str) == Some(NEON_MODEL));
        let efforts: Vec<String> = option("thought_level")
            .and_then(|levels| levels.get("options"))
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|level| level.get("value").and_then(Value::as_str))
            .map(str::to_owned)
            .collect();
        let offer = neon.map(|choice| ModelOffer {
            display_name: choice
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or(NEON_MODEL)
                .to_owned(),
            default_effort: if efforts.iter().any(|effort| effort == DEFAULT_EFFORT) {
                DEFAULT_EFFORT.to_owned()
            } else {
                efforts
                    .first()
                    .cloned()
                    .unwrap_or_else(|| DEFAULT_EFFORT.to_owned())
            },
            efforts,
        });
        let mut catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        catalog.configuration_seen = true;
        catalog.offer = offer;
    }

    fn validate_model(&self, model: &str) -> Result<(), RpcError> {
        if model != NEON_MODEL && wire::native_model(model) != Some(NEON_MODEL) {
            return Err(invalid(format!(
                "Antigravity conversations use {}, not {model}",
                wire::model_id(NEON_MODEL)
            )));
        }
        let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        if catalog.configuration_seen && catalog.offer.is_none() {
            return Err(RpcError::new(
                RpcCode::Unavailable,
                "Gemini 4 Neon is not available to the signed-in Google account",
            ));
        }
        Ok(())
    }

    fn validate_effort(&self, effort: &str) -> Result<String, RpcError> {
        let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        let allowed = match &catalog.offer {
            Some(offer) => offer.efforts.iter().any(|known| known == effort),
            None => matches!(effort, "low" | "medium" | "high" | "xhigh"),
        };
        if allowed {
            Ok(effort.to_owned())
        } else {
            Err(invalid(format!(
                "Gemini 4 Neon does not offer thinking level {effort}"
            )))
        }
    }

    fn default_effort(&self) -> String {
        self.catalog
            .lock()
            .expect("Antigravity catalog poisoned")
            .offer
            .as_ref()
            .map_or_else(
                || DEFAULT_EFFORT.to_owned(),
                |offer| offer.default_effort.clone(),
            )
    }

    fn refuse_when_closing(&self) -> Result<(), RpcError> {
        if self.closing.is_cancelled() {
            return Err(RpcError::new(
                RpcCode::Unavailable,
                "RemoteCoder is restarting; send this again in a moment",
            ));
        }
        Ok(())
    }

    async fn emit(&self, notification: Value) {
        let _ = self
            .events
            .send(AntigravityEvent::Notification(notification))
            .await;
    }

    pub(super) async fn snapshot(&self, thread_id: &str) -> Result<ThreadRecord, RpcError> {
        if !valid_thread_id(thread_id) {
            return Err(invalid("threadId must name an Antigravity conversation"));
        }
        let slot = match self
            .active
            .lock()
            .expect("Antigravity turns poisoned")
            .get(thread_id)
        {
            Some(Slot::Running(turn)) => Some(Some(Arc::clone(&turn.record))),
            Some(Slot::Starting) => Some(None),
            None => None,
        };
        match slot {
            Some(Some(record)) => {
                let mut record = record.lock().expect("Antigravity record poisoned").clone();
                self.store.overlay(&mut record);
                Ok(record)
            }
            Some(None) => self.load(thread_id).await,
            None => {
                let mut record = self.load(thread_id).await?;
                record.settle_unfinished(
                    TurnStatus::Failed,
                    UNSAVED_ENDING,
                    crate::time::unix_millis(),
                );
                Ok(record)
            }
        }
    }

    async fn load(&self, thread_id: &str) -> Result<ThreadRecord, RpcError> {
        let store = Arc::clone(&self.store);
        let id = thread_id.to_owned();
        tokio::task::spawn_blocking(move || store.load(&id))
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, error.to_string()))?
            .map_err(|error| RpcError::new(RpcCode::Internal, format!("{error:#}")))?
            .ok_or_else(|| missing_thread(thread_id))
    }

    async fn persist(&self, record: ThreadRecord) -> Result<ThreadRecord, RpcError> {
        let store = Arc::clone(&self.store);
        tokio::task::spawn_blocking(move || store.save(record))
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, error.to_string()))?
            .map_err(save_error)
    }

    async fn persist_turn(
        &self,
        record: ThreadRecord,
        effort: Option<String>,
    ) -> Result<ThreadRecord, RpcError> {
        let Some(effort) = effort else {
            return self.persist(record).await;
        };
        let store = Arc::clone(&self.store);
        tokio::task::spawn_blocking(move || store.save_with_effort(record, &effort))
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, error.to_string()))?
            .map_err(save_error)
    }

    async fn store_effort(
        &self,
        thread_id: &str,
        effort: String,
    ) -> Result<ThreadRecord, RpcError> {
        let store = Arc::clone(&self.store);
        let id = thread_id.to_owned();
        tokio::task::spawn_blocking(move || store.set_effort(&id, &effort))
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, error.to_string()))?
            .map_err(save_error)?
            .ok_or_else(|| missing_thread(thread_id))
    }
}

fn missing_thread(thread_id: &str) -> RpcError {
    invalid(format!(
        "Antigravity conversation {thread_id} was not found"
    ))
}

fn save_error(error: anyhow::Error) -> RpcError {
    match error.downcast_ref::<StoreFull>() {
        Some(full) => RpcError::new(RpcCode::Capacity, full.to_string()),
        None => RpcError::new(
            RpcCode::Internal,
            format!("Saving the Antigravity conversation failed: {error:#}"),
        ),
    }
}

fn discovery_session(path: &std::path::Path) -> Option<String> {
    let bytes = crate::storage::private_state::read_bounded(path, 256).ok()??;
    String::from_utf8(bytes)
        .ok()
        .filter(|id| !id.is_empty() && id.bytes().all(|byte| byte.is_ascii_graphic()))
}

async fn prompt_result(
    sequence: usize,
    pending: PendingResponse,
) -> (usize, Result<Value, AcpError>) {
    (sequence, pending.response().await)
}

async fn initialize(process: &AcpProcess) -> Result<Value, String> {
    call(
        process,
        "initialize",
        json!({
            "protocolVersion": 1,
            "clientCapabilities": {"fs": {"readTextFile": false, "writeTextFile": false}, "terminal": false},
            "clientInfo": {"name": "remotecoder", "title": "RemoteCoder", "version": env!("CARGO_PKG_VERSION")},
        }),
        INITIALIZE_LIMIT,
    )
    .await
}

async fn call(
    process: &AcpProcess,
    method: &'static str,
    params: Value,
    limit: Duration,
) -> Result<Value, String> {
    process
        .call(method, params)
        .await
        .map_err(|error| error.describe())?
        .within(limit)
        .await
        .map_err(|error| error.describe())
}

fn current_value<'a>(config: &'a Value, option: &str) -> Option<&'a str> {
    config
        .as_array()?
        .iter()
        .find(|entry| entry.get("id").and_then(Value::as_str) == Some(option))?
        .get("currentValue")?
        .as_str()
}

async fn sleep_until(deadline: Option<Instant>) {
    match deadline {
        Some(deadline) => tokio::time::sleep_until(deadline).await,
        None => std::future::pending().await,
    }
}

fn thread_param(params: &Value) -> Result<&str, RpcError> {
    params
        .get("threadId")
        .and_then(Value::as_str)
        .ok_or_else(|| invalid("threadId is required"))
}

fn string_param(params: &Value, key: &str) -> Option<String> {
    params.get(key).and_then(Value::as_str).map(str::to_owned)
}

fn invalid(message: impl Into<String>) -> RpcError {
    RpcError::new(RpcCode::InvalidParams, message)
}

fn cursor_error() -> RpcError {
    RpcError::new(RpcCode::InvalidRequest, "invalid cursor")
        .with_data(RpcData::Kind(ErrorKind::HistoryCursorInvalid))
}
