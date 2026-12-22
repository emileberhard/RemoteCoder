use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::{StreamExt, stream::FuturesUnordered};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::AsyncReadExt;
use tokio::sync::{OnceCell, mpsc, oneshot, watch};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use super::acp::{AcpError, AcpEvent, AcpProcess, PendingResponse, Permissions};
use super::dictation::{DictationReader, Dictations, Projection};
use super::quota::{self, QuotaHandle};
use super::store::{
    Header, INTERRUPTED_BY_STOP, MAX_CWD_BYTES, MAX_PROMPT_BYTES, MAX_REPLY_BYTES, MAX_STEER_BYTES,
    MAX_TITLE_BYTES, RestartTurn, StepKind, Store, StoreFull, ThreadRecord, ToolProjection,
    TurnKind, TurnRecord, TurnStatus, UNSAVED_ENDING,
};
use super::{
    AntigravitySettings, LEGACY_MODEL, bounded_prefix, new_thread_id, timeline, valid_thread_id,
    wire,
};
use crate::agents::mcp::{McpTokenLease, McpTokens};
use crate::files::upload::UploadStore;
use crate::providers::claude::projection::{
    ItemsListParams, ItemsView, SortDirection, TurnsListParams, paginate,
};
use crate::providers::dictation::upload_unavailable;
use crate::providers::input::{UserInput, wrap_app_context};
use crate::rpc::RpcError;
use crate::rpc::error::{ErrorKind, RpcCode, RpcData};
use crate::wire::gateway::ConversationSettingsUpdate;

mod jobs;
#[path = "queue.rs"]
mod queue;

use crate::providers::queued_messages::{QueueDrains, QueuedMessages};
#[path = "side.rs"]
mod side;

use side::{ForkCollectors, ForkError, ForkOutcome, ForkTarget, ForkWork, SideWorker};

enum TurnCommand {
    Steer(SteerRequest),
    Fork {
        work: ForkWork,
        result: oneshot::Sender<Result<ForkOutcome, ForkError>>,
    },
}

pub(crate) use jobs::{JobRefusal, JobTurn};

use super::outcome::SessionBaseline;
use super::routes::{
    AUTO, AUTO_NAME, GeminiRouter, InferenceRoute, Models, SUBSCRIPTION, TurnLaunch,
};
use super::store::TurnSelection;
use crate::providers::router::{Router, RouterConfig};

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
    Journal {
        event: &'static str,
        fields: Value,
    },
    CompletionAlert {
        thread_id: String,
        turn_id: String,
        status: &'static str,
        prompt: String,
        reply: Option<String>,
        cwd: String,
    },
    ActiveTurnsChanged,
    CompactionRequested(crate::turns::TurnKey),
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

#[derive(Clone, Default)]
pub(crate) struct SessionContext {
    pub(crate) text: String,
    pub(crate) carries_history: bool,
}

pub(crate) struct TurnRequest {
    kind: TurnKind,
    pub(crate) thread_id: String,
    pub(crate) text: String,
    pub(crate) image_count: u8,
    pub(crate) prompt: Vec<Value>,
    dictations: Option<Arc<Dictations>>,
    pub(crate) session_context: SessionContext,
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
            kind: TurnKind::User,
            thread_id: thread_id.to_owned(),
            text,
            image_count: image_count as u8,
            prompt,
            dictations: Dictations::parse(&params["input"])?.map(Arc::new),
            session_context: SessionContext::default(),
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

#[derive(Default)]
struct Catalog {
    models: Models,
    default_model: Option<String>,
    efforts: Vec<String>,
    default_effort: Option<String>,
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
    kind: TurnKind,
    compact_after: bool,
    coordinated: bool,
    turn_id: String,
    process: Option<crate::platform::process::ProcessInstance>,
    commands: mpsc::Sender<TurnCommand>,
    started_at_ms: i64,
    prompt_preview: String,
    stop: CancellationToken,
    record: Arc<Mutex<ThreadRecord>>,
    finished: watch::Receiver<bool>,
}

struct TurnContext {
    kind: TurnKind,
    thread_id: String,
    turn_id: String,
    dictations: Option<Arc<Dictations>>,
    dictation_route: OnceCell<bool>,
    session_context: SessionContext,
    coordination_socket: Option<PathBuf>,
    cwd: PathBuf,
    selection: TurnSelection,
    requested_route: Option<String>,
    recovered_launch: Option<TurnLaunch>,
    session_id: Option<String>,
    record: Arc<Mutex<ThreadRecord>>,
    stop: CancellationToken,
    finished: watch::Sender<bool>,
    recovery_ready: Option<watch::Receiver<bool>>,
    recovery_requires_job_route: bool,
    side_done: Option<watch::Receiver<bool>>,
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
    previous_context: Option<u64>,
}

pub(crate) enum TurnEvidence {
    Running,
    Recovering,
    Ended {
        status: &'static str,
        error: Option<String>,
    },
    Unknown,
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
    side: Mutex<HashMap<String, SideWorker>>,
    side_permits: Arc<tokio::sync::Semaphore>,
    compaction_grants: Mutex<HashMap<String, String>>,
    queued_messages: Arc<QueuedMessages>,
    queue_drains: QueueDrains,
    queue_served: std::sync::atomic::AtomicBool,
    queue_mutation: tokio::sync::Mutex<()>,
    catalog: Mutex<Catalog>,
    titles: tokio::sync::Mutex<()>,
    events: mpsc::Sender<AntigravityEvent>,
    quota: QuotaHandle,
    gemini_router: GeminiRouter,
    uploads: Option<UploadStore>,
    dictation_reader: DictationReader,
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
        router: Option<Arc<Router>>,
        uploads: Option<UploadStore>,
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
        tokio::task::spawn_blocking({
            let settings = settings.clone();
            let store = Arc::clone(&store);
            move || super::migration::split_thread_stores(&settings, &store)
        })
        .await??;
        let closing = CancellationToken::new();
        let tasks = TaskTracker::new();
        let quota = quota::spawn_actor(
            &tasks,
            closing.clone(),
            settings.clone(),
            account.clone(),
            events.clone(),
        );
        let queued_messages = Arc::new(QueuedMessages::open(settings.state_dir.join("queues")));
        let provider = Arc::new(Self {
            settings,
            account,
            mcp_tokens,
            tool_media,
            store,
            active: Mutex::default(),
            side: Mutex::default(),
            side_permits: Arc::new(tokio::sync::Semaphore::new(4)),
            compaction_grants: Mutex::default(),
            queued_messages,
            queue_drains: QueueDrains::default(),
            queue_served: std::sync::atomic::AtomicBool::new(false),
            queue_mutation: tokio::sync::Mutex::default(),
            catalog: Mutex::default(),
            titles: tokio::sync::Mutex::default(),
            events,
            quota,
            gemini_router: GeminiRouter::new(router),
            uploads,
            dictation_reader: DictationReader::default(),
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
        session_context: SessionContext,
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
        let input = turn
            .dictation_model_text
            .as_deref()
            .unwrap_or_else(|| bounded_prefix(&turn.input, MAX_PROMPT_BYTES));
        let image_count = turn.image_count;
        let mut notice = format!(
            "{RECOVERY_NOTICE} RemoteCoder turn: {turn_id}.\n\nOriginal request ({image_count} attached images, omitted from this continuation):\n{input}"
        );
        for step in &turn.steps {
            if let StepKind::Steer {
                dictation_model_text: Some(text),
                ..
            } = &step.kind
            {
                notice.push_str("\n\nSubsequent steering already submitted in this turn. Check the native history before replaying it:\n");
                notice.push_str(text);
            }
        }
        let request = TurnRequest {
            kind: TurnKind::User,
            thread_id,
            text: String::new(),
            image_count: 0,
            prompt: vec![json!({"type":"text","text":notice})],
            dictations: None,
            session_context,
            coordination_socket: coordination_socket.filter(|_| restart.job),
            client_id: None,
            model: None,
            effort: None,
        };
        self.launch_turn(
            record,
            turn,
            request,
            Some((ready, session_id)),
            None,
            |_, _| {},
        )
        .await;
        Ok(())
    }

    pub(crate) fn legacy_model_rows(self: &Arc<Self>) -> Vec<Value> {
        let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        let Some(name) = catalog.models.get(LEGACY_MODEL) else {
            drop(catalog);
            self.spawn_discovery();
            return Vec::new();
        };
        let default = catalog
            .efforts
            .iter()
            .find(|effort| *effort == DEFAULT_EFFORT)
            .or_else(|| catalog.efforts.first())
            .map_or(DEFAULT_EFFORT, String::as_str);
        vec![model_row(
            LEGACY_MODEL,
            name,
            &catalog.efforts,
            Some(default),
            false,
        )]
    }

    pub(crate) async fn model_rows(self: &Arc<Self>) -> Vec<Value> {
        self.spawn_discovery();
        let dictation_evidence = async {
            let reader = self.dictation_reader().await;
            let native_catalog = if reader {
                self.gemini_router
                    .native_catalog()
                    .await
                    .unwrap_or_default()
            } else {
                Default::default()
            };
            (reader, native_catalog)
        };
        let (routed, (reader, catalog_audio)) =
            tokio::join!(self.gemini_router.auto_models(), dictation_evidence);
        let routed = routed.unwrap_or_default();
        let mut models: Models = routed
            .iter()
            .map(|(id, model)| (id.clone(), model.name.clone()))
            .collect();
        let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        models.extend(catalog.models.clone());
        models
            .into_iter()
            .map(|(id, name)| {
                let mut row = model_row(
                    &id,
                    &name,
                    &catalog.efforts,
                    catalog.default_effort.as_deref(),
                    catalog.default_model.as_deref() == Some(&id),
                );
                if reader
                    && (routed.get(&id).is_some_and(|model| model.audio)
                        || catalog_audio
                            .get(&id)
                            .is_some_and(|model| model.catalog_audio))
                {
                    row["dictationInput"] = json!("file");
                }
                row
            })
            .collect()
    }

    pub(crate) fn health(&self) -> Value {
        let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        let status = match catalog.healthy {
            Some(true) => "ok",
            Some(false) => "unavailable",
            None => "unknown",
        };
        let quota = self.quota.snapshot();
        let mut features = vec![
            "titleRegeneration",
            "compaction",
            "fork",
            "changes",
            "agents",
        ];
        if self.serves_queue() {
            features.push("queue");
        }
        json!({
            "enabled": true,
            "steersRunningTurns": true,
            "features": features,
            "status": status,
            "plan": catalog.plan,
            "modelAvailable": catalog.configuration_seen.then_some(!catalog.models.is_empty()),
            "error": catalog.error,
            "quota": quota,
        })
    }

    pub(crate) fn add_thread_routes(&self, value: &mut Value) {
        let quota = self.quota.snapshot();
        let mut subscription = json!({
            "id": SUBSCRIPTION,
            "name": self.subscription_name(),
        });
        if let Some(windows) = quota.windows {
            subscription["quota"] = json!(windows);
        }
        let mut gemini = vec![json!({"id": AUTO, "name": AUTO_NAME}), subscription];
        if let Some(options) = value
            .pointer_mut("/route_options/gemini")
            .and_then(Value::as_array_mut)
        {
            gemini.append(options);
        }
        value["route_options"]["gemini"] = json!(gemini);
        value["gemini_route"] = json!(self.store.default_route());
        for (thread, route) in self.store.routes() {
            value["routes"][thread] = json!(route);
        }
    }

    pub(crate) fn thread_route(&self, thread: &str) -> Option<String> {
        self.store.routes().remove(thread)
    }

    fn subscription_name(&self) -> String {
        self.catalog
            .lock()
            .expect("Antigravity catalog poisoned")
            .plan
            .clone()
            .unwrap_or_else(|| "Google AI subscription".into())
    }

    pub(crate) async fn set_route(
        &self,
        thread_id: &str,
        route: Option<String>,
    ) -> Result<(), RpcError> {
        self.refuse_when_closing()?;
        if !valid_thread_id(thread_id) {
            return Err(invalid("Invalid Antigravity conversation"));
        }
        self.validate_route(route.as_deref()).await?;
        let _admission = self.admission.lock().await;
        self.refuse_when_closing()?;
        if self
            .active
            .lock()
            .expect("Antigravity turns poisoned")
            .contains_key(thread_id)
        {
            return Err(RpcError::new(
                RpcCode::Conflict,
                "Change the provider after the current turn finishes",
            ));
        }
        let record = self.load(thread_id).await?;
        if record.turn_in_progress() {
            return Err(RpcError::new(
                RpcCode::Conflict,
                "Change the provider after the current turn finishes",
            ));
        }
        let store = Arc::clone(&self.store);
        let id = thread_id.to_owned();
        tokio::task::spawn_blocking(move || store.set_route(&id, route))
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, error.to_string()))?
            .map_err(save_error)?
            .ok_or_else(|| missing_thread(thread_id))?;
        Ok(())
    }

    pub(crate) async fn set_default_route(&self, route: String) -> Result<(), RpcError> {
        self.refuse_when_closing()?;
        if !crate::providers::claude::valid_id(&route) {
            return Err(invalid("Choose a valid Gemini route"));
        }
        self.validate_route(Some(&route)).await?;
        let _admission = self.admission.lock().await;
        self.refuse_when_closing()?;
        let store = Arc::clone(&self.store);
        tokio::task::spawn_blocking(move || store.set_default_route(&route))
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, error.to_string()))?
            .map_err(save_error)
    }

    pub(crate) async fn validate_route(&self, route: Option<&str>) -> Result<(), RpcError> {
        if let Some(route) = route.filter(|route| !matches!(*route, SUBSCRIPTION | AUTO)) {
            let options = self.gemini_router.options().await.map_err(|_| {
                RpcError::new(RpcCode::Unavailable, "Gemini router routes are unavailable")
            })?;
            if !options.iter().any(|option| option.id == route) {
                return Err(invalid(
                    "This Gemini inference route is unavailable for this gateway",
                ));
            }
        }
        Ok(())
    }

    pub(crate) fn client_health(&self, routes: bool) -> Value {
        let mut health = self.health();
        if !routes {
            let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
            health["modelAvailable"] = json!(
                catalog
                    .configuration_seen
                    .then_some(catalog.models.contains_key(LEGACY_MODEL))
            );
        }
        health
    }

    pub(crate) async fn check_quota(&self) -> bool {
        self.quota.check_now().await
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

    pub(crate) async fn recorded_selection(
        &self,
        thread_id: &str,
    ) -> Result<(String, Option<String>), RpcError> {
        let record = self.snapshot(thread_id).await?;
        Ok((
            wire::model_id(&record.model),
            (!record.effort.is_empty()).then_some(record.effort),
        ))
    }

    pub(crate) async fn turn_selection(
        &self,
        thread_id: &str,
        turn_id: &str,
    ) -> Result<Option<(String, Option<String>)>, RpcError> {
        let record = self.snapshot(thread_id).await?;
        Ok(record
            .turns
            .into_iter()
            .find(|turn| turn.id == turn_id)
            .and_then(|turn| turn.selection)
            .map(|selection| {
                (
                    wire::model_id(&selection.model),
                    (!selection.effort.is_empty()).then_some(selection.effort),
                )
            }))
    }

    pub(crate) async fn turn_evidence(
        &self,
        thread_id: &str,
        turn_id: &str,
    ) -> anyhow::Result<TurnEvidence> {
        if !self.owns_thread(thread_id) {
            return Ok(TurnEvidence::Unknown);
        }
        let _admission = self.admission.lock().await;
        if self.store.restart_turn(thread_id).as_deref() == Some(turn_id) {
            return Ok(TurnEvidence::Recovering);
        }
        let running = matches!(self.active.lock().expect("Antigravity turns poisoned").get(thread_id),
            Some(Slot::Running(turn)) if turn.turn_id == turn_id);
        if running {
            return Ok(if self.closing.is_cancelled() {
                TurnEvidence::Recovering
            } else {
                TurnEvidence::Running
            });
        }
        let record = self.snapshot(thread_id).await?;
        Ok(match record.turns.iter().find(|turn| turn.id == turn_id) {
            Some(turn) if turn.status != TurnStatus::InProgress => TurnEvidence::Ended {
                status: turn.status.wire(),
                error: turn.error.clone(),
            },
            _ => TurnEvidence::Unknown,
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
        let model = match string_param(params, "model") {
            Some(model) => self.validate_model(&model).await?,
            None => self.default_model()?,
        };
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
            model,
            effort.clone(),
            cwd.clone(),
            crate::time::unix_millis().div_euclid(1000),
        );
        let record = self.persist(record).await?;
        Ok(json!({
            "thread": self.thread_header(&record.header(), Vec::new())?,
            "model": wire::model_id(&record.model),
            "modelProvider": wire::MODEL_PROVIDER,
            "cwd": cwd,
            "reasoningEffort": (!effort.is_empty()).then_some(&effort),
            "rcSelectedEffort": effort,
        }))
    }

    pub(crate) async fn read_thread(&self, params: &Value) -> Result<Value, RpcError> {
        let record = self.snapshot(thread_param(params)?).await?;
        let turns = if params.get("includeTurns").and_then(Value::as_bool) == Some(true) {
            wire::full_turns(&record)
        } else {
            Vec::new()
        };
        Ok(json!({"thread": self.thread_header(&record.header(), turns)?}))
    }

    pub(crate) async fn resume_thread(&self, params: &Value) -> Result<Value, RpcError> {
        let record = self.snapshot(thread_param(params)?).await?;
        self.resumed_thread_response(&record)
    }

    fn resumed_thread_response(&self, record: &ThreadRecord) -> Result<Value, RpcError> {
        let header = record.header();
        let effort = match &header.applied_effort {
            Some(applied) => applied.as_deref(),
            None => Some(record.effort.as_str()),
        };
        Ok(json!({
            "thread": self.thread_header(&header, Vec::new())?,
            "model": wire::model_id(&record.model),
            "modelProvider": wire::MODEL_PROVIDER,
            "cwd": record.cwd,
            "reasoningEffort": effort,
            "rcSelectedEffort": record.effort,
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
        let model = self.validate_model(&settings.model).await?;
        if settings.service_tier.flatten().is_some() {
            return Err(invalid("Gemini has no service tiers"));
        }
        let effort = settings
            .effort
            .as_deref()
            .map(|effort| self.validate_effort(effort))
            .transpose()?;
        let record = self
            .store_selection(&settings.thread_id, model, effort)
            .await?;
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

    pub(crate) fn list_threads(
        &self,
        params: &Value,
        hidden: impl Fn(&str) -> bool,
    ) -> Result<Value, RpcError> {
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
                !hidden(&header.thread_id)
                    && after.as_ref().is_none_or(|after| {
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
            "data": page.iter().map(|header| self.thread_header(header, Vec::new())).collect::<Result<Vec<_>, _>>()?,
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
            .begin_turn(request, None, on_admitted)
            .await
            .map_err(Refusal::into_error)?;
        Ok(
            json!({"turn": {"id": turn.id, "items": [], "itemsView": "full", "status": turn.status.wire()}}),
        )
    }

    pub(crate) async fn request_compaction(&self, thread_id: &str, turn_id: &str) -> bool {
        let mut active = self.active.lock().expect("Antigravity turns poisoned");
        let Some(Slot::Running(turn)) = active.get_mut(thread_id) else {
            return false;
        };
        if turn.turn_id != turn_id
            || turn.kind != TurnKind::User
            || turn.coordinated
            || turn.stop.is_cancelled()
        {
            return false;
        }
        turn.compact_after = true;
        true
    }

    pub(crate) async fn start_compaction(
        self: &Arc<Self>,
        thread_id: &str,
        after_turn: Option<&str>,
    ) -> Result<(), RpcError> {
        let request = TurnRequest {
            kind: TurnKind::Compaction,
            thread_id: thread_id.to_owned(),
            text: String::new(),
            image_count: 0,
            prompt: vec![json!({"type":"text","text":"/compact"})],
            dictations: None,
            session_context: SessionContext::default(),
            coordination_socket: None,
            client_id: None,
            model: None,
            effort: None,
        };
        self.begin_turn(request, after_turn, |_, _| {})
            .await
            .map_err(Refusal::into_error)?;
        Ok(())
    }

    async fn begin_turn(
        self: &Arc<Self>,
        request: TurnRequest,
        after_turn: Option<&str>,
        on_admitted: impl FnOnce(&str, &str) + Send,
    ) -> Result<TurnRecord, Refusal> {
        let model = match &request.model {
            Some(model) => Some(self.validate_model(model).await.map_err(Refusal::Final)?),
            None => None,
        };
        let _admission = self.admission.lock().await;
        self.refuse_when_closing().map_err(Refusal::Retry)?;
        if let Some(dictations) = &request.dictations {
            self.validate_dictations(Arc::clone(dictations))
                .await
                .map_err(Refusal::Final)?;
            if let Some(client_id) = &request.client_id
                && let Some(previous) = self
                    .snapshot(&request.thread_id)
                    .await
                    .map_err(Refusal::Final)?
                    .turns
                    .into_iter()
                    .find(|turn| turn.client_id.as_ref() == Some(client_id))
            {
                return if previous.dictation_fingerprint.as_ref() == Some(&dictations.fingerprint) {
                    Ok(previous)
                } else {
                    Err(Refusal::Final(RpcError::new(
                        RpcCode::Conflict,
                        "the message identity already names a different input",
                    )))
                };
            }
        }
        let grant = self
            .compaction_grants
            .lock()
            .expect("Antigravity compaction grants poisoned")
            .remove(&request.thread_id);
        if after_turn.is_some_and(|turn| grant.as_deref() != Some(turn)) {
            return Err(Refusal::Retry(RpcError::new(
                RpcCode::Conflict,
                "Gemini has moved on from the turn that requested compaction",
            )));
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
        let side_done = self.preempt_side(&request.thread_id);
        let prepared = self.prepare_turn(&request, model, effort).await;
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
        if let (Some(uploads), Some(dictations), Some(client)) =
            (&self.uploads, &request.dictations, &request.client_id)
        {
            uploads
                .playback()
                .record(
                    uploads,
                    dictations.playback_binding(&request.thread_id, client),
                )
                .await;
        }
        self.launch_turn(record, turn.clone(), request, None, side_done, on_admitted)
            .await;
        Ok(turn)
    }

    async fn launch_turn(
        self: &Arc<Self>,
        record: ThreadRecord,
        turn: TurnRecord,
        request: TurnRequest,
        recovery: Option<(watch::Receiver<bool>, Option<String>)>,
        side_done: Option<watch::Receiver<bool>>,
        on_admitted: impl FnOnce(&str, &str) + Send,
    ) {
        let (recovery_ready, session_id) = match recovery {
            Some((ready, session_id)) => (Some(ready), session_id),
            None => (None, record.session_id.clone()),
        };
        let recovery_requires_job_route = turn.restart.as_ref().is_some_and(|restart| restart.job);
        let stop = CancellationToken::new();
        let (finished, finished_rx) = watch::channel(false);
        let (commands, incoming) = mpsc::channel(8);
        let requested_route = record.route.clone();
        let selection = turn.selection.clone().unwrap_or_else(|| TurnSelection {
            model: record.model.clone(),
            effort: record.effort.clone(),
        });
        let context = TurnContext {
            kind: request.kind,
            thread_id: request.thread_id.clone(),
            turn_id: turn.id.clone(),
            dictations: request.dictations,
            dictation_route: OnceCell::new(),
            session_context: request.session_context,
            coordination_socket: request.coordination_socket,
            cwd: if record.cwd.is_empty() {
                self.settings.native_home.clone()
            } else {
                PathBuf::from(&record.cwd)
            },
            selection,
            requested_route,
            recovered_launch: turn.launch.clone(),
            session_id,
            record: Arc::new(Mutex::new(record)),
            stop: stop.clone(),
            finished,
            recovery_ready,
            recovery_requires_job_route,
            side_done,
        };
        self.active
            .lock()
            .expect("Antigravity turns poisoned")
            .insert(
                context.thread_id.clone(),
                Slot::Running(ActiveTurn {
                    kind: request.kind,
                    compact_after: false,
                    coordinated: context.coordination_socket.is_some(),
                    turn_id: turn.id.clone(),
                    process: None,
                    commands,
                    started_at_ms: turn.started_at_ms,
                    prompt_preview: turn.prompt_preview().into_owned(),
                    stop,
                    record: Arc::clone(&context.record),
                    finished: finished_rx,
                }),
            );
        let thread_id = context.thread_id.clone();
        on_admitted(&thread_id, &turn.id);
        let _ = self.events.send(AntigravityEvent::ActiveTurnsChanged).await;
        let provider = Arc::clone(self);
        self.tasks.spawn(async move {
            let outcome = provider.drive(&context, incoming, request.prompt).await;
            provider.finish(&context, outcome).await;
        });
    }

    async fn prepare_turn(
        &self,
        request: &TurnRequest,
        model: Option<String>,
        effort: Option<String>,
    ) -> Result<(ThreadRecord, TurnRecord), RpcError> {
        let mut record = self.load(&request.thread_id).await?;
        if request.kind == TurnKind::Compaction && record.session_id.is_none() {
            return Err(invalid("This Gemini conversation has no native session"));
        }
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
            kind: request.kind,
            id: crate::ids::new_session_uuid(),
            user_item_id: crate::ids::new_session_uuid(),
            agent_item_id: crate::ids::new_session_uuid(),
            client_id: request.client_id.clone(),
            input: request.text.clone(),
            dictation_model_text: None,
            dictation_delivery: Vec::new(),
            dictation_fingerprint: request
                .dictations
                .as_ref()
                .map(|clips| clips.fingerprint.clone()),
            image_count: request.image_count,
            reply: String::new(),
            status: TurnStatus::InProgress,
            error: None,
            started_at_ms: now_ms,
            completed_at_ms: None,
            steps: Vec::new(),
            hidden_steps: None,
            compactions: Some(0),
            inspection: Default::default(),
            step_usage: Default::default(),
            hidden_thought_open: false,
            restart: None,
            launch: None,
            inference_route: None,
            applied_effort: None,
            serving_provider: None,
            failure_class: None,
            selection: None,
        };
        record.turns.push(turn.clone());
        record.updated_at = now_ms.div_euclid(1000);
        let record = self.persist_turn(record, model, effort).await?;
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
        let counts = std::mem::take(&mut turn.inspection).unhandled_updates;
        let completion = wire::turn_completed(thread_id, turn);
        self.persist(record).await?;
        if !counts.is_empty() {
            self.turn_journal(
                thread_id,
                turn_id,
                "antigravity_unhandled_update_counts",
                json!({"counts":counts}),
            )
            .await;
        }
        self.emit(completion).await;
        Ok(true)
    }

    pub(crate) fn interruptible_turn_id(&self, thread_id: &str) -> Option<String> {
        self.active_turn_id(thread_id)
            .or_else(|| self.store.restart_turn(thread_id))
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
                    if turn.kind == TurnKind::Compaction {
                        return Err(RpcError::new(
                            RpcCode::Conflict,
                            "Wait for compaction to finish before sending",
                        ));
                    }
                    turn.commands.clone()
                }
                _ => return Err(not_running()),
            }
        };
        let (result, response) = oneshot::channel();
        let rejection = not_running();
        route
            .try_send(TurnCommand::Steer(SteerRequest { input, result }))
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

    pub(crate) fn active_turn_id(&self, thread_id: &str) -> Option<String> {
        let active = self.active.lock().expect("Antigravity turns poisoned");
        match active.get(thread_id) {
            Some(Slot::Running(turn)) if !turn.stop.is_cancelled() => Some(turn.turn_id.clone()),
            _ => None,
        }
    }

    async fn dictation_reader(&self) -> bool {
        self.uploads.is_some()
            && self
                .dictation_reader
                .verified(&self.settings, &self.account)
                .await
    }

    async fn validate_dictations(&self, dictations: Arc<Dictations>) -> Result<(), RpcError> {
        let uploads = self.uploads.clone();
        tokio::task::spawn_blocking(move || dictations.validate(uploads.as_ref()))
            .await
            .map_err(|_| upload_unavailable())?
    }

    async fn project_dictations(
        &self,
        context: &TurnContext,
        launch: &TurnLaunch,
        dictations: Option<&Arc<Dictations>>,
        max_text: usize,
    ) -> Result<Projection, RpcError> {
        let Some(dictations) = dictations.cloned() else {
            return Ok(Projection::default());
        };
        let reader = self.dictation_reader().await
            && *context
                .dictation_route
                .get_or_init(|| async {
                    let model = &context.selection.model;
                    match launch {
                        TurnLaunch::Native => {
                            self.gemini_router
                                .native_catalog()
                                .await
                                .is_ok_and(|models| {
                                    models.get(model).is_some_and(|model| model.catalog_audio)
                                })
                        }
                        TurnLaunch::Router { route } => {
                            self.gemini_router.models(route).await.is_ok_and(|models| {
                                models.get(model).is_some_and(|model| model.audio)
                            })
                        }
                    }
                })
                .await;
        let uploads = self.uploads.clone();
        tokio::task::spawn_blocking(move || dictations.project(uploads.as_ref(), reader, max_text))
            .await
            .map_err(|_| upload_unavailable())?
    }

    async fn dispatch_steer(
        &self,
        context: &TurnContext,
        process: &AcpProcess,
        session_id: &str,
        launch: &TurnLaunch,
        mut request: TurnRequest,
    ) -> Result<Option<PendingResponse>, RpcError> {
        let projected = self
            .project_dictations(
                context,
                launch,
                request.dictations.as_ref(),
                MAX_STEER_BYTES / 2,
            )
            .await?;
        if let Some(text) = &projected.text {
            request.prompt[0] = json!({"type":"text", "text":text});
        }
        let playback = request.client_id.as_ref().and_then(|client| {
            request
                .dictations
                .as_ref()?
                .playback_binding(&context.thread_id, client)
        });
        let steer = timeline::new_step(
            crate::ids::new_session_uuid(),
            StepKind::Steer {
                input: request.text,
                image_count: request.image_count,
                client_id: request.client_id,
                dictation_fingerprint: request
                    .dictations
                    .as_ref()
                    .map(|clips| clips.fingerprint.clone()),
                dictation_model_text: projected.text,
                dictation_delivery: projected.delivery,
            },
            crate::time::unix_millis(),
        );
        {
            let mut record = context.record.lock().expect("Antigravity record poisoned");
            let turn = record.turn_mut(&context.turn_id).expect("active turn");
            if let StepKind::Steer { client_id: Some(wanted), input, image_count, dictation_fingerprint, .. } = &steer.kind
                && let Some(StepKind::Steer { input: saved_input, image_count: saved_images, dictation_fingerprint: saved_fingerprint, .. }) =
                    turn.steps.iter().map(|step| &step.kind).find(|kind|
                        matches!(kind, StepKind::Steer { client_id: Some(saved), .. } if saved == wanted))
            {
                return if input == saved_input && image_count == saved_images && dictation_fingerprint == saved_fingerprint {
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
            if retained + size(&steer.kind) > MAX_STEER_BYTES || !turn.activity_fits(&steer, None) {
                return Err(RpcError::new(
                    RpcCode::Capacity,
                    "The Antigravity turn has reached its steering history limit",
                ));
            }
        }
        self.refuse_when_closing()?;
        if context.stop.is_cancelled() {
            return Err(steer_turn_not_running(&context.thread_id, &context.turn_id));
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
        if let Some(uploads) = &self.uploads {
            uploads.playback().record(uploads, playback).await;
        }
        for notification in notifications {
            self.emit(notification).await;
        }
        Ok(Some(pending))
    }

    async fn publish_turn_started(
        &self,
        context: &TurnContext,
        launch: Option<&TurnLaunch>,
        route: Option<InferenceRoute>,
        projection: Projection,
    ) -> Result<(), RpcError> {
        let record = {
            let mut record = context.record.lock().expect("Antigravity record poisoned");
            let turn = record
                .turn_mut(&context.turn_id)
                .expect("Antigravity owns turn");
            turn.launch = launch.cloned();
            turn.selection = Some(context.selection.clone());
            turn.inference_route = route;
            if context.dictations.is_some() {
                turn.dictation_model_text = projection.text;
                turn.dictation_delivery = projection.delivery;
            }
            record.clone()
        };
        let record = self.persist(record).await?;
        let turn = record.turns.last().expect("Antigravity owns turn");
        let thread_id = &context.thread_id;
        self.emit(wire::turn_started(thread_id, turn)).await;
        if context.recovery_ready.is_none() && context.kind == TurnKind::User {
            let user_item = wire::user_item(turn);
            self.emit(wire::item_started(
                thread_id,
                &turn.id,
                user_item.clone(),
                turn.started_at_ms,
            ))
            .await;
            self.emit(wire::item_completed(
                thread_id,
                &turn.id,
                user_item,
                turn.started_at_ms,
            ))
            .await;
        }
        Ok(())
    }

    async fn resolve_launch(
        &self,
        context: &TurnContext,
    ) -> Result<(TurnLaunch, InferenceRoute), String> {
        let (requested, host_default) = match &context.requested_route {
            Some(route) => (route.clone(), false),
            None => (self.store.default_route(), true),
        };
        let choice = match (&context.recovered_launch, requested.as_str()) {
            (Some(TurnLaunch::Native), _) | (None, SUBSCRIPTION) => SUBSCRIPTION.to_owned(),
            (Some(TurnLaunch::Router { route }), _) => route.clone(),
            (None, AUTO) => {
                let snapshot = self.quota.snapshot();
                let decide = |snapshot: &quota::QuotaSnapshot| {
                    super::routes::native_available(snapshot, crate::time::unix_seconds())
                };
                let available = match decide(&snapshot) {
                    Some(available) if !self.quota.refresh_pending(snapshot.revision) => {
                        Some(available)
                    }
                    _ => decide(&self.quota.refresh(snapshot.revision).await),
                };
                if available == Some(false) {
                    AUTO
                } else {
                    SUBSCRIPTION
                }
                .to_owned()
            }
            (None, route) => route.to_owned(),
        };
        let from_host_default = host_default && context.recovered_launch.is_none();
        let route = match choice.as_str() {
            SUBSCRIPTION => return Ok((TurnLaunch::Native, InferenceRoute {
                id: choice, name: self.subscription_name(),
            })),
            AUTO => InferenceRoute { id: choice.clone(), name: AUTO_NAME.to_owned() },
            id => self.gemini_router.options().await.map_err(|_| {
                format!("Could not verify the saved Gemini inference route {id}; check the router and retry")
            })?.into_iter().find(|option| option.id == id).ok_or_else(|| if from_host_default {
                format!("This host's default Gemini inference route {id} is no longer available. Choose another in Accounts & Usage.")
            } else {
                format!("The saved Gemini inference route {id} is no longer available. Choose another route.")
            })?,
        };
        Ok((TurnLaunch::Router { route: choice }, route))
    }

    async fn drive(
        &self,
        context: &TurnContext,
        mut steers: mpsc::Receiver<TurnCommand>,
        prompt: Vec<Value>,
    ) -> Outcome {
        let outcome = self.drive_turn(context, &mut steers, prompt).await;
        steers.close();
        while let Ok(request) = steers.try_recv() {
            if let TurnCommand::Steer(request) = request {
                let _ = request.result.send(Err(steer_turn_not_running(
                    &context.thread_id,
                    &context.turn_id,
                )));
            }
        }
        outcome
    }

    async fn drive_turn(
        &self,
        context: &TurnContext,
        steers: &mut mpsc::Receiver<TurnCommand>,
        mut model_prompt: Vec<Value>,
    ) -> Outcome {
        if let Some(mut done) = context.side_done.clone() {
            let _ = done.wait_for(|done| *done).await;
        }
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
        let resolved = tokio::select! {
            biased;
            () = context.stop.cancelled() => return Outcome::Interrupted(None),
            () = self.closing.cancelled() => return self.shutdown_outcome(),
            resolved = self.resolve_launch(context) => resolved,
        };
        let launch = match resolved {
            Ok((launch, route)) => {
                let projection = tokio::select! {
                    biased;
                    () = context.stop.cancelled() => return Outcome::Interrupted(None),
                    () = self.closing.cancelled() => return self.shutdown_outcome(),
                    projection = self.project_dictations(context, &launch, context.dictations.as_ref(), MAX_PROMPT_BYTES) => projection,
                };
                let projection = match projection {
                    Ok(projection) => projection,
                    Err(error) => return Outcome::Failed(error.message),
                };
                if let Some(text) = &projection.text {
                    model_prompt[0] = json!({"type":"text", "text":text});
                }
                if let Err(error) = self
                    .publish_turn_started(context, Some(&launch), Some(route), projection)
                    .await
                {
                    return Outcome::Failed(error.message);
                }
                launch
            }
            Err(message) => {
                let _ = self
                    .publish_turn_started(context, None, None, Projection::default())
                    .await;
                return Outcome::Failed(message);
            }
        };
        let opened = tokio::select! {
            biased;
            () = context.stop.cancelled() => return Outcome::Interrupted(None),
            () = self.closing.cancelled() => return self.shutdown_outcome(),
            opened = self.open(context, &launch) => opened,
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
        let baseline = SessionBaseline::capture(
            &self
                .settings
                .profile_dir
                .join(AntigravitySettings::thread_store(&context.thread_id)),
            &session_id,
        )
        .await;
        if let Ok(baseline) = &baseline {
            let mut record = context.record.lock().expect("Antigravity record poisoned");
            if let Some(turn) = record.turn_mut(&context.turn_id) {
                turn.inspection
                    .checkpoint_cursor
                    .get_or_insert(baseline.initial_cursor());
            }
        }
        if context.stop.is_cancelled() || self.closing.is_cancelled() {
            process.shutdown().await;
            return if context.stop.is_cancelled() {
                Outcome::Interrupted(None)
            } else {
                self.shutdown_outcome()
            };
        }
        let prompt = process
            .call(
                "session/prompt",
                json!({"sessionId": session_id, "prompt": model_prompt}),
            )
            .await;
        let prompt = match prompt {
            Ok(prompt) => prompt,
            Err(error) => {
                process.shutdown().await;
                return Outcome::Interrupted(Some(error.describe()));
            }
        };
        let collectors = ForkCollectors::default();
        let fork_stop = CancellationToken::new();
        let mut forks = FuturesUnordered::new();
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
                    let request = match request {
                        TurnCommand::Fork { work, mut result } => {
                            if forks.len() >= 2 {
                                let _ = result.send(Err(ForkError::capacity()));
                            } else if !result.is_closed() {
                                let process = &process;
                                let collectors = &collectors;
                                let session_id = &session_id;
                                let launch = &launch;
                                let stop = fork_stop.child_token();
                                forks.push(async move {
                                    let target = ForkTarget {
                                        thread_id: &context.thread_id,
                                        session_id,
                                        cwd: &context.cwd,
                                        model: &context.selection.model,
                                        launch,
                                    };
                                    let work = self.perform_fork(process, collectors, target, work, &stop);
                                    tokio::pin!(work);
                                    let outcome = tokio::select! {
                                        outcome = &mut work => outcome,
                                        () = result.closed() => {
                                            stop.cancel();
                                            let _ = work.await;
                                            return;
                                        }
                                    };
                                    if let Err(Ok(ForkOutcome::Detached { session_id })) = result.send(outcome)
                                        && let Err(error) = self.store.add_discard(&context.thread_id, &session_id)
                                    {
                                        tracing::warn!(thread = %context.thread_id, %error, "Antigravity fork discard could not be recorded");
                                    }
                                });
                            }
                            continue;
                        }
                        TurnCommand::Steer(request) => request,
                    };
                    if responses.len() >= 8 {
                        let _ = request.result.send(Err(RpcError::new(RpcCode::Capacity,
                            "Antigravity already has too many messages steering this turn")));
                        continue;
                    }
                    if context.stop.is_cancelled() || self.closing.is_cancelled() {
                        let _ = request.result.send(Err(RpcError::draining()));
                        continue;
                    }
                    match self.dispatch_steer(context, &process, &session_id, &launch, request.input).await {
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
                    if event.session_id != session_id {
                        collectors.apply(event);
                        continue;
                    }
                    self.apply(context, &session_id, event, &mut state, &baseline).await;
                    if state.overflowed && cancel_deadline.is_none() {
                        let _ = process.notify("session/cancel", json!({"sessionId": session_id})).await;
                        cancel_deadline = Some(Instant::now() + CANCEL_LIMIT);
                    }
                }
                Some(()) = forks.next() => {}
            }
        };
        fork_stop.cancel();
        let shutdown_deadline = Instant::now() + RESTART_CANCEL_LIMIT;
        while !forks.is_empty() {
            tokio::select! {
                () = tokio::time::sleep_until(shutdown_deadline) => break,
                Some(()) = forks.next() => {}
                Some(event) = events.recv() => {
                    if event.session_id == session_id {
                        self.apply(context, &session_id, event, &mut state, &baseline).await;
                    } else {
                        collectors.apply(event);
                    }
                }
            }
        }
        drop(forks);
        while let Ok(event) = events.try_recv() {
            if event.session_id == session_id {
                self.apply(context, &session_id, event, &mut state, &baseline)
                    .await;
            }
        }
        process.shutdown().await;
        if !self.collect_checkpoints(context, &baseline).await {
            self.update_turn(context, |turn, _| {
                turn.compactions = None;
                Vec::new()
            })
            .await;
        }
        if state.overflowed {
            return Outcome::Failed(REPLY_TOO_LONG.to_owned());
        }
        if !context.stop.is_cancelled() && !self.closing.is_cancelled() {
            let provider_failure = async {
                if matches!(launch, TurnLaunch::Router { .. })
                    && let Some(result) = self
                        .gemini_router
                        .outcome(
                            &context.thread_id,
                            &context.turn_id,
                            &context.selection.model,
                        )
                        .await
                {
                    if let Some(id) = result.provider {
                        let observed_route = if matches!(&launch, TurnLaunch::Router { route } if route == &id)
                        {
                            None
                        } else {
                            let name = self
                                .gemini_router
                                .options()
                                .await
                                .ok()
                                .and_then(|options| {
                                    options.into_iter().find(|option| option.id == id)
                                })
                                .map_or_else(|| id.clone(), |option| option.name);
                            Some(InferenceRoute {
                                id: id.clone(),
                                name,
                            })
                        };
                        self.update_turn(context, |turn, _| {
                            turn.serving_provider = Some(id);
                            if let Some(route) = observed_route {
                                turn.inference_route = Some(route);
                            }
                            Vec::new()
                        })
                        .await;
                    }
                    if let Some(error) = result.error {
                        self.update_turn(context, |turn, _| {
                            turn.failure_class = Some(format!("http{}", error.status));
                            Vec::new()
                        })
                        .await;
                        let message = if error.message.is_empty() {
                            format!("The Gemini inference router returned HTTP {}", error.status)
                        } else {
                            error.message
                        };
                        return Some(message);
                    }
                }
                if let Ok(baseline) = baseline
                    && let Some(failure) = baseline.failure().await
                {
                    if failure.quota_exhausted && matches!(launch, TurnLaunch::Native) {
                        self.quota.exhausted();
                    }
                    self.update_turn(context, |turn, _| {
                        turn.failure_class = Some(
                            if failure.quota_exhausted {
                                "quotaExhausted"
                            } else {
                                "nativeError"
                            }
                            .into(),
                        );
                        Vec::new()
                    })
                    .await;
                    return Some(failure.message);
                }
                None
            };
            let failure = tokio::select! {
                biased;
                () = self.closing.cancelled() => None,
                () = context.stop.cancelled() => None,
                failure = provider_failure => failure,
            };
            if let Some(failure) = failure {
                return Outcome::Failed(failure);
            }
        }
        match result {
            None | Some(Err(AcpError::Closed(_))) if restarting && !context.stop.is_cancelled() => {
                self.shutdown_outcome()
            }
            None => Outcome::Interrupted(None),
            Some(Ok(value)) => match value.get("stopReason").and_then(Value::as_str) {
                Some("end_turn")
                    if context.kind == TurnKind::Compaction
                        && context
                            .record
                            .lock()
                            .expect("Antigravity record poisoned")
                            .turns
                            .last()
                            .is_some_and(|turn| turn.compactions == Some(0)) =>
                {
                    Outcome::Failed("Gemini did not compact the conversation".to_owned())
                }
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

    async fn open(
        &self,
        context: &TurnContext,
        launch: &TurnLaunch,
    ) -> Result<OpenSession, String> {
        let selection = &context.selection;
        let inference = match launch {
            TurnLaunch::Native => None,
            TurnLaunch::Router { route } => {
                let models = if route == AUTO {
                    self.gemini_router.auto_models().await
                } else {
                    self.gemini_router.models(route).await
                }
                .map_err(|_| format!("Could not read Gemini models for inference route {route}"))?;
                if !models.contains_key(&selection.model) {
                    return Err(format!(
                        "Gemini model {} is unavailable on inference route {route}",
                        selection.model
                    ));
                }
                let config = self
                    .gemini_router
                    .config()
                    .map_err(|error| error.to_string())?
                    .clone();
                let read = config.clone();
                let key = tokio::task::spawn_blocking(move || read.key())
                    .await
                    .map_err(|_| "Could not read the llm-router key")?
                    .map_err(|error| error.to_string())?;
                self.install_router_models(&config, &key).await?;
                Some((config, route, key))
            }
        };
        if let Err(error) = self.sweep_discards(&context.thread_id).await {
            tracing::warn!(error = %error.message, "Antigravity fork cleanup failed");
        }
        let cwd = &context.cwd;
        let (process, events) = AcpProcess::spawn(
            &self.settings,
            &self.account,
            cwd,
            &AntigravitySettings::thread_store(&context.thread_id),
            context.coordination_socket.as_deref(),
            inference
                .as_ref()
                .map(|(config, route, key)| super::acp::RouterEnvironment {
                    base: config.inference_base(),
                    route,
                    key,
                    thread: &context.thread_id,
                    turn: &context.turn_id,
                }),
            Permissions::Bypass,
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
                Some(prompt) => format!("{prompt}\n\n{}", context.session_context.text),
                None => context.session_context.text.clone(),
            };
            params["_meta"]["antigravity"]["systemPrompt"]["append"] = json!(append);
        } else {
            let _ = self
                .events
                .send(AntigravityEvent::SessionContextUnavailable {
                    thread_id: context.thread_id.clone(),
                })
                .await;
            if profile_prompt.is_some() || context.session_context.carries_history {
                return Err("Antigravity does not advertise systemPrompt.append, so this chat's instructions or earlier conversation cannot reach it".into());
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
        let config = result.get("configOptions").cloned().unwrap_or(Value::Null);
        let model_id = &selection.model;
        if !config_choices(&config, "model").any(|(value, _)| value == model_id)
            && current_value(&config, "model") != Some(model_id.as_str())
        {
            return Err(format!(
                "Gemini model {model_id} is unavailable on this turn’s inference route"
            ));
        }
        let config = self
            .confirm(&process, &session_id, config, "model", model_id)
            .await?;
        if config_option(&config, "thought_level").is_some() {
            let config = if context.selection.effort.is_empty() {
                config
            } else {
                self.confirm(
                    &process,
                    &session_id,
                    config,
                    "thought_level",
                    &context.selection.effort,
                )
                .await?
            };
            let applied = current_value(&config, "thought_level").map(str::to_owned);
            self.update_turn(context, |turn, _| {
                turn.applied_effort = applied;
                Vec::new()
            })
            .await;
        }
        Ok(OpenSession {
            process,
            events,
            session_id,
            token,
        })
    }

    async fn install_router_models(&self, config: &RouterConfig, key: &str) -> Result<(), String> {
        let models = self
            .gemini_router
            .auto_models()
            .await
            .map_err(|_| "Could not read Gemini models from llm-router")?;
        let efforts = self
            .catalog
            .lock()
            .expect("Antigravity catalog poisoned")
            .efforts
            .clone();
        let profile = self.settings.profile_dir.clone();
        let compact_at = super::model_list::auto_compact_tokens(&profile)?;
        let candidates = super::model_list::entries(&models, &efforts, compact_at);
        let gateway = format!("{}/via/{AUTO}", config.inference_base());
        let list = super::model_list::known_to_agy(
            &self.settings,
            &self.account,
            (&gateway, key),
            candidates,
        )
        .await?;
        tokio::task::spawn_blocking(move || super::model_list::install(&profile, list))
            .await
            .map_err(|_| "Writing agy's Gemini model list stopped".to_owned())?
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
        match timeline::tool_input(update).0 {
            ToolProjection::Mcp { server, tool } => Some((server, tool)),
            _ => None,
        }
    }

    async fn apply(
        &self,
        context: &TurnContext,
        session_id: &str,
        event: AcpEvent,
        state: &mut StreamState,
        baseline: &Result<SessionBaseline, &'static str>,
    ) {
        if event.session_id != session_id || context.kind == TurnKind::Compaction {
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
                if let Some(used) = count("used")
                    && state
                        .previous_context
                        .replace(used)
                        .is_some_and(|previous| used < previous)
                {
                    self.collect_checkpoints(context, baseline).await;
                }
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
            kind => {
                let kind = kind
                    .filter(|name| {
                        !name.is_empty()
                            && name.len() <= 96
                            && name.bytes().all(|byte| {
                                byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-')
                            })
                    })
                    .unwrap_or("<invalid>");
                let (kind, first) = {
                    let mut record = context.record.lock().expect("Antigravity record poisoned");
                    let Some(turn) = record.turn_mut(&context.turn_id) else {
                        return;
                    };
                    let counts = &mut turn.inspection.unhandled_updates;
                    let kind = if counts.len() >= 64 && !counts.contains_key(kind) {
                        "<overflow>"
                    } else {
                        kind
                    };
                    let count = counts.entry(kind.to_owned()).or_default();
                    *count += 1;
                    (kind, *count == 1)
                };
                if first {
                    self.turn_journal(
                        &context.thread_id,
                        &context.turn_id,
                        "antigravity_unhandled_update",
                        json!({"update": kind}),
                    )
                    .await;
                }
            }
        }
    }

    async fn collect_checkpoints(
        &self,
        context: &TurnContext,
        baseline: &Result<SessionBaseline, &'static str>,
    ) -> bool {
        let cursor = {
            let mut record = context.record.lock().expect("Antigravity record poisoned");
            record
                .turn_mut(&context.turn_id)
                .and_then(|turn| turn.inspection.checkpoint_cursor)
        };
        let checkpoints = match baseline {
            Ok(baseline) => baseline.checkpoints(cursor).await,
            Err(reason) => Err(*reason),
        };
        match checkpoints {
            Ok(checkpoints) => {
                if let Some(&last) = checkpoints.last() {
                    self.update_turn(context, |turn, now_ms| {
                        turn.inspection.checkpoint_cursor = Some(last);
                        checkpoints
                            .into_iter()
                            .flat_map(|idx| {
                                timeline::compaction(&context.thread_id, turn, idx, now_ms)
                            })
                            .collect()
                    })
                    .await;
                }
                true
            }
            Err(reason) => {
                let first = {
                    let mut record = context.record.lock().expect("Antigravity record poisoned");
                    record.turn_mut(&context.turn_id).is_some_and(|turn| {
                        !std::mem::replace(&mut turn.inspection.checkpoint_error_reported, true)
                    })
                };
                if first {
                    self.turn_journal(
                        &context.thread_id,
                        &context.turn_id,
                        "antigravity_checkpoint_read_unavailable",
                        json!({"reason": reason}),
                    )
                    .await;
                }
                false
            }
        }
    }

    async fn turn_journal(
        &self,
        thread_id: &str,
        turn_id: &str,
        event: &'static str,
        mut fields: Value,
    ) {
        fields["threadId"] = json!(thread_id);
        fields["turnId"] = json!(turn_id);
        let _ = self
            .events
            .send(AntigravityEvent::Journal { event, fields })
            .await;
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
        let (record, mut turn, closed, counts) = {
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
            let suspended = context.kind == TurnKind::User
                && !context.stop.is_cancelled()
                && matches!(outcome, Outcome::Suspended);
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
                Outcome::Suspended if context.stop.is_cancelled() || context.kind == TurnKind::Compaction => (TurnStatus::Interrupted, None),
                Outcome::Suspended => (TurnStatus::Interrupted, Some("Restart interrupted the turn before Antigravity returned a native session ID".into())),
                Outcome::Interrupted(reason) => (TurnStatus::Interrupted, reason),
                Outcome::Failed(message) => (TurnStatus::Failed, Some(message)),
            };
            if turn.restart.is_none() {
                turn.completed_at_ms = Some(now_ms);
            }
            let counts = if turn.restart.is_none() {
                std::mem::take(&mut turn.inspection).unhandled_updates
            } else {
                Default::default()
            };
            let closed = timeline::close_all(&context.thread_id, turn, now_ms);
            let turn = turn.clone();
            (record, turn, closed, counts)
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
        let compact_after = {
            let _admission = self.admission.lock().await;
            if let Err(error) = self.sweep_discards(&context.thread_id).await {
                tracing::warn!(error = %error.message, "Antigravity fork cleanup failed");
            }
            let ended = self
                .active
                .lock()
                .expect("Antigravity turns poisoned")
                .remove(&context.thread_id);
            let requested = matches!(ended, Some(Slot::Running(ended)) if ended.compact_after)
                && turn.status == TurnStatus::Completed;
            if requested {
                self.compaction_grants
                    .lock()
                    .expect("Antigravity compaction grants poisoned")
                    .insert(context.thread_id.clone(), turn.id.clone());
            }
            requested
        };
        for notification in closed {
            self.emit(notification).await;
        }
        if turn.restart.is_none() {
            if !counts.is_empty() {
                self.turn_journal(
                    &context.thread_id,
                    &context.turn_id,
                    "antigravity_unhandled_update_counts",
                    json!({"counts":counts}),
                )
                .await;
            }
            self.emit(wire::turn_completed(&context.thread_id, &turn))
                .await;
            if context.kind == TurnKind::User
                && (!self.restarting.is_cancelled() || turn.status != TurnStatus::Interrupted)
            {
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
                        prompt: turn.prompt_preview().into_owned(),
                        reply: latest_message,
                        cwd: context.cwd.to_string_lossy().into(),
                    })
                    .await;
            }
        }
        if compact_after {
            let _ = self
                .events
                .send(AntigravityEvent::CompactionRequested(
                    crate::turns::TurnKey::new(&context.thread_id, &turn.id),
                ))
                .await;
        }
        self.request_queue_drain(&context.thread_id);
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
                Ok(()) => {
                    catalog.discovery_attempts = 0;
                    provider.quota.request_once();
                }
                Err(error) => {
                    catalog.healthy = Some(false);
                    catalog.error = Some(error);
                }
            }
        });
    }

    async fn discover(&self) -> Result<(), String> {
        let cwd = &self.settings.state_dir;
        let (process, _events) = AcpProcess::spawn(
            &self.settings,
            &self.account,
            cwd,
            &AntigravitySettings::discovery_store(),
            None,
            None,
            Permissions::Bypass,
        )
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

    fn observe_config(&self, config: &Value) {
        if config_option(config, "model").is_none() {
            return;
        }
        let models = config_choices(config, "model")
            .filter(|(id, _)| super::valid_model_id(id))
            .map(|(id, name)| (id.to_owned(), name.unwrap_or(id).to_owned()))
            .collect::<Models>();
        let default_model = current_value(config, "model").filter(|id| models.contains_key(*id));
        let efforts = config_choices(config, "thought_level")
            .map(|(id, _)| id.to_owned())
            .collect();
        let default_effort = current_value(config, "thought_level").map(str::to_owned);
        let mut catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        catalog.configuration_seen = true;
        catalog.default_model = default_model.map(str::to_owned);
        catalog.models = models;
        catalog.efforts = efforts;
        catalog.default_effort = default_effort;
    }

    async fn validate_model(&self, model: &str) -> Result<String, RpcError> {
        let model = wire::native_model(model).unwrap_or(model);
        if !super::valid_model_id(model) {
            return Err(invalid(format!("Invalid Gemini model {model}")));
        }
        let native = {
            let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
            catalog.models.contains_key(model)
                || (!catalog.configuration_seen && model == LEGACY_MODEL)
        };
        if native
            || self
                .gemini_router
                .auto_models()
                .await
                .is_ok_and(|models| models.contains_key(model))
        {
            return Ok(model.to_owned());
        }
        Err(RpcError::new(
            RpcCode::Unavailable,
            format!("Gemini model {model} is unavailable on this gateway"),
        ))
    }

    fn default_model(&self) -> Result<String, RpcError> {
        self.catalog
            .lock()
            .expect("Antigravity catalog poisoned")
            .default_model
            .clone()
            .ok_or_else(|| {
                RpcError::new(
                    RpcCode::Unavailable,
                    "Antigravity has not reported its default Gemini model",
                )
            })
    }

    fn validate_effort(&self, effort: &str) -> Result<String, RpcError> {
        let catalog = self.catalog.lock().expect("Antigravity catalog poisoned");
        if catalog.efforts.iter().any(|known| known == effort)
            || (catalog.efforts.is_empty() && matches!(effort, "low" | "medium" | "high" | "xhigh"))
        {
            Ok(effort.to_owned())
        } else {
            Err(invalid(format!(
                "Gemini does not offer thinking level {effort}"
            )))
        }
    }

    fn default_effort(&self) -> String {
        self.catalog
            .lock()
            .expect("Antigravity catalog poisoned")
            .default_effort
            .clone()
            .unwrap_or_default()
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
        model: Option<String>,
        effort: Option<String>,
    ) -> Result<ThreadRecord, RpcError> {
        if model.is_none() && effort.is_none() {
            return self.persist(record).await;
        }
        let store = Arc::clone(&self.store);
        tokio::task::spawn_blocking(move || {
            store.save_selection(record, model.as_deref(), effort.as_deref())
        })
        .await
        .map_err(|error| RpcError::new(RpcCode::Internal, error.to_string()))?
        .map_err(save_error)
    }

    async fn store_selection(
        &self,
        thread_id: &str,
        model: String,
        effort: Option<String>,
    ) -> Result<ThreadRecord, RpcError> {
        let store = Arc::clone(&self.store);
        let id = thread_id.to_owned();
        tokio::task::spawn_blocking(move || store.set_selection(&id, &model, effort.as_deref()))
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

fn model_row(
    id: &str,
    name: &str,
    efforts: &[String],
    default_effort: Option<&str>,
    is_default: bool,
) -> Value {
    let id = wire::model_id(id);
    json!({
        "id": id, "model": id, "displayName": name,
        "description": "", "hidden": false,
        "supportedReasoningEfforts": efforts.iter()
            .map(|effort| json!({"reasoningEffort": effort, "description": ""})).collect::<Vec<_>>(),
        "defaultReasoningEffort": default_effort,
        "inputModalities": ["text"], "dictationInput": "text", "supportsPersonality": false,
        "additionalSpeedTiers": [], "serviceTiers": [], "isDefault": is_default,
        "agentProvider": wire::MODEL_PROVIDER,
    })
}

fn config_option<'a>(config: &'a Value, id: &str) -> Option<&'a Value> {
    config
        .as_array()?
        .iter()
        .find(|option| option.get("id").and_then(Value::as_str) == Some(id))
}

fn config_choices<'a>(
    config: &'a Value,
    id: &str,
) -> impl Iterator<Item = (&'a str, Option<&'a str>)> {
    config_option(config, id)
        .and_then(|option| option.get("options"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|choice| {
            Some((
                choice.get("value")?.as_str()?,
                choice.get("name").and_then(Value::as_str),
            ))
        })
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
