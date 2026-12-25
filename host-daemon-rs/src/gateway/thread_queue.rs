use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use serde_json::{Map, Value, json};
use tokio::task::JoinSet;
use tracing::warn;

use super::Gateway;
use crate::providers::ConversationProvider;
use crate::providers::antigravity::Antigravity;
use crate::providers::claude::ClaudeSupervisor;
use crate::providers::queued_messages::{
    Queue, QueueAddError, QueueWriteUncertain, QueuedMessage, QueuedOutcome,
};
use crate::rpc::error::RpcCode;
use crate::rpc::{RpcError, RpcResult};
use anyhow::Result;

const DRAIN_CONCURRENCY: usize = 4;
const SWEEP_INTERVAL: Duration = Duration::from_secs(30);
const MAX_LIST_PAGE: usize = 100;

fn required<'a>(params: &'a Value, field: &str) -> Result<&'a str, RpcError> {
    params
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| RpcError::new(RpcCode::InvalidParams, format!("{field} is required")))
}

pub(super) fn submission(entry: &QueuedMessage) -> Value {
    json!({"id": entry.id, "input": entry.input, "clientUserMessageId": entry.id})
}

pub(super) fn queue_page(queue: &Queue, params: &Value) -> RpcResult {
    let offset = match params.get("cursor").filter(|cursor| !cursor.is_null()) {
        Some(cursor) => cursor
            .as_str()
            .and_then(|cursor| cursor.parse::<usize>().ok())
            .ok_or_else(|| {
                RpcError::new(RpcCode::InvalidRequest, "invalid queue pagination cursor")
            })?,
        None => 0,
    };
    let limit = params
        .get("limit")
        .and_then(Value::as_u64)
        .map_or(MAX_LIST_PAGE, |limit| {
            (limit as usize).clamp(1, MAX_LIST_PAGE)
        });
    let data = queue
        .entries
        .iter()
        .skip(offset)
        .take(limit)
        .map(submission)
        .collect::<Vec<_>>();
    let next_cursor =
        (offset + data.len() < queue.entries.len()).then(|| (offset + data.len()).to_string());
    let mut response = json!({"data": data, "nextCursor": next_cursor});
    if let Some(hold) = &queue.hold {
        response["hold"] = json!(hold);
    }
    Ok(response)
}
fn started_turn(turn_id: &str) -> Value {
    json!({"turn": {"id": turn_id, "items": [], "itemsView": "full", "status": "inProgress"}})
}

trait QueueHost: Send + Sync + 'static {
    fn provider(&self) -> ConversationProvider;
    fn recovery_pending(&self, thread: &str) -> impl Future<Output = Result<bool>> + Send;
    fn recovery_carries(&self, thread: &str, id: &str)
    -> impl Future<Output = Result<bool>> + Send;
    fn queue_add(
        &self,
        thread: &str,
        id: &str,
        input: Value,
    ) -> impl Future<Output = Result<QueuedMessage, QueueAddError>> + Send;
    fn queued_messages(&self, thread: &str) -> impl Future<Output = Result<Queue>> + Send;
    fn queue_delete(&self, thread: &str, id: &str) -> impl Future<Output = Result<bool>> + Send;
    fn queue_ready(
        &self,
        thread: &str,
    ) -> impl Future<Output = Result<Option<QueuedMessage>>> + Send;
    fn queued_cwd(&self, thread: &str) -> impl Future<Output = Result<Option<String>>> + Send;
    fn start_next_queued(
        &self,
        thread: &str,
        head: &QueuedMessage,
        request: &Map<String, Value>,
    ) -> impl Future<Output = QueuedOutcome> + Send;
    fn start_queued_now(
        &self,
        thread: &str,
        entry: &QueuedMessage,
    ) -> impl Future<Output = Result<String, RpcError>> + Send;
    fn queue_drain_requests(&self) -> impl Future<Output = Vec<String>> + Send;
    fn finish_queue_drain(&self, thread: &str) -> bool;
    fn sweep_queue_drains(&self);
    fn defer_queue(&self, thread: &str, reason: &str) -> bool;
}

#[derive(Clone)]
struct ClaudeQueueHost {
    gateway: Arc<Gateway>,
    agent: Arc<ClaudeSupervisor>,
    client_id: u64,
}

impl QueueHost for ClaudeQueueHost {
    fn provider(&self) -> ConversationProvider {
        ConversationProvider::Claude
    }

    async fn recovery_pending(&self, thread: &str) -> Result<bool> {
        self.gateway.claude_restart.has_pending_for(thread).await
    }

    async fn recovery_carries(&self, thread: &str, id: &str) -> Result<bool> {
        self.gateway.claude_restart.carries_input(thread, id).await
    }

    async fn queue_add(
        &self,
        thread: &str,
        id: &str,
        input: Value,
    ) -> Result<QueuedMessage, QueueAddError> {
        self.agent.queue_add(thread, id, input).await
    }

    async fn queued_messages(&self, thread: &str) -> Result<Queue> {
        self.agent.queued_messages(thread).await
    }

    async fn queue_delete(&self, thread: &str, id: &str) -> Result<bool> {
        self.agent.queue_delete(thread, id).await
    }

    async fn queue_ready(&self, thread: &str) -> Result<Option<QueuedMessage>> {
        self.agent.queue_ready(thread).await
    }

    async fn queued_cwd(&self, thread: &str) -> Result<Option<String>> {
        self.agent
            .queued_cwd(thread)
            .await
            .map_err(|error| anyhow::anyhow!("{error}"))
    }

    async fn start_next_queued(
        &self,
        thread: &str,
        head: &QueuedMessage,
        request: &Map<String, Value>,
    ) -> QueuedOutcome {
        self.gateway
            .capture_queued_start(
                0,
                request,
                self.agent.start_next_queued(thread, &head.id),
                |outcome| match outcome {
                    QueuedOutcome::Started(turn_id) => Some(turn_id.clone()),
                    _ => None,
                },
            )
            .await
    }

    async fn start_queued_now(
        &self,
        thread: &str,
        entry: &QueuedMessage,
    ) -> Result<String, RpcError> {
        let request = self.gateway.queued_turn_start(self, thread, entry).await;
        self.gateway
            .capture_queued_start(
                self.client_id,
                &request,
                Box::pin(self.agent.start_queued_now(thread, &entry.id)),
                |started| started.as_ref().ok().cloned(),
            )
            .await
            .map_err(RpcError::from)
    }

    async fn queue_drain_requests(&self) -> Vec<String> {
        self.agent.queue_drain_requests().await
    }
    fn finish_queue_drain(&self, thread: &str) -> bool {
        self.agent.finish_queue_drain(thread)
    }
    fn sweep_queue_drains(&self) {
        self.agent.sweep_queue_drains();
    }
    fn defer_queue(&self, thread: &str, reason: &str) -> bool {
        self.agent.defer_queue(thread, reason)
    }
}

#[derive(Clone)]
struct AntigravityQueueHost {
    gateway: Arc<Gateway>,
    provider: Arc<Antigravity>,
    client_id: u64,
}

impl QueueHost for AntigravityQueueHost {
    fn provider(&self) -> ConversationProvider {
        ConversationProvider::Antigravity
    }

    async fn recovery_pending(&self, thread: &str) -> Result<bool> {
        self.provider.recovery_pending(thread).await
    }

    async fn recovery_carries(&self, thread: &str, id: &str) -> Result<bool> {
        self.provider.recovery_carries(thread, id).await
    }

    async fn queue_add(
        &self,
        thread: &str,
        id: &str,
        input: Value,
    ) -> Result<QueuedMessage, QueueAddError> {
        self.provider.queue_add(thread, id, input).await
    }

    async fn queued_messages(&self, thread: &str) -> Result<Queue> {
        self.provider.queued_messages(thread).await
    }

    async fn queue_delete(&self, thread: &str, id: &str) -> Result<bool> {
        self.provider.queue_delete(thread, id).await
    }

    async fn queue_ready(&self, thread: &str) -> Result<Option<QueuedMessage>> {
        self.provider.queue_ready(thread).await
    }

    async fn queued_cwd(&self, thread: &str) -> Result<Option<String>> {
        self.provider.queued_cwd(thread).await
    }

    async fn start_next_queued(
        &self,
        thread: &str,
        head: &QueuedMessage,
        _request: &Map<String, Value>,
    ) -> QueuedOutcome {
        let context = self.gateway.antigravity_turn_context(thread).await;
        self.provider.start_next_queued(thread, head, context).await
    }

    async fn start_queued_now(
        &self,
        thread: &str,
        entry: &QueuedMessage,
    ) -> Result<String, RpcError> {
        let context = self.gateway.antigravity_turn_context(thread).await;
        let turn = self
            .provider
            .start_queued_now(thread, entry, context)
            .await?;
        if self.client_id != 0 {
            self.gateway
                .device_tools
                .record_turn_driver(self.client_id, thread, &turn);
        }
        Ok(turn)
    }

    async fn queue_drain_requests(&self) -> Vec<String> {
        self.provider.queue_drain_requests().await
    }

    fn finish_queue_drain(&self, thread: &str) -> bool {
        self.provider.finish_queue_drain(thread)
    }

    fn sweep_queue_drains(&self) {
        self.provider.sweep_queue_drains();
    }

    fn defer_queue(&self, thread: &str, reason: &str) -> bool {
        self.provider.defer_queue(thread, reason)
    }
}

impl Gateway {
    pub(super) async fn open_claude_queue(&self) {
        let Some(agent) = self.claude_agent() else {
            return;
        };
        match agent.wait_for_notification_ingress().await {
            Ok(()) => self.claude_queue_ready.store(true, Ordering::Release),
            Err(error) => {
                warn!(error = %format!("{error:#}"), "Claude queued messages are unavailable");
            }
        }
    }

    pub(super) fn serves_claude_queue(&self) -> bool {
        self.claude_queue_ready.load(Ordering::Acquire)
    }

    pub(super) async fn thread_queue_rpc(
        self: &Arc<Self>,
        method: &str,
        client_id: u64,
        params: &Value,
    ) -> RpcResult {
        let thread = required(params, "threadId")?;
        let _guard = self.native_queue_guard(thread, method).await?;
        match ConversationProvider::for_thread(thread) {
            ConversationProvider::Claude => {
                if method == "thread/queue/add" && !self.serves_claude_queue() {
                    return Err(RpcError::queue_unsupported());
                }
                let agent = self.claude_agent().ok_or_else(|| {
                    RpcError::new(RpcCode::Internal, "Claude agent is not running")
                })?;
                let host = ClaudeQueueHost {
                    gateway: Arc::clone(self),
                    agent,
                    client_id,
                };
                self.queue_rpc_for(&host, method, params).await
            }
            ConversationProvider::Antigravity => {
                let provider = self
                    .antigravity()
                    .filter(|provider| provider.serves_queue())
                    .cloned()
                    .ok_or_else(RpcError::queue_unsupported)?;
                let host = AntigravityQueueHost {
                    gateway: Arc::clone(self),
                    provider,
                    client_id,
                };
                self.queue_rpc_for(&host, method, params).await
            }
            ConversationProvider::Codex => Err(RpcError::queue_unsupported()),
        }
    }

    async fn queue_rpc_for(
        &self,
        agent: &impl QueueHost,
        method: &str,
        params: &Value,
    ) -> RpcResult {
        match method {
            "thread/queue/add" => self.thread_queue_add(agent, params).await,
            "thread/queue/list" => self.thread_queue_list(agent, params).await,
            "thread/queue/delete" => self.thread_queue_delete(agent, params).await,
            "thread/queue/start" => self.thread_queue_start(agent, params).await,
            _ => Err(RpcError::queue_unsupported()),
        }
    }

    async fn thread_queue_add(&self, agent: &impl QueueHost, params: &Value) -> RpcResult {
        let thread = required(params, "threadId")?;
        let id = required(params, "clientUserMessageId")?;
        let input = params
            .get("input")
            .filter(|input| input.is_array())
            .cloned()
            .ok_or_else(|| RpcError::new(RpcCode::InvalidParams, "input is required"))?;
        if agent
            .recovery_carries(thread, id)
            .await
            .map_err(|error| queue_unread(&error))?
        {
            return Err(already_started());
        }
        match agent.queue_add(thread, id, input).await {
            Ok(entry) => Ok(json!({"queuedSubmission": submission(&entry)})),
            Err(QueueAddError::Invalid(message)) => {
                Err(RpcError::new(RpcCode::InvalidParams, message))
            }
            Err(QueueAddError::Started) => Err(already_started()),
            Err(QueueAddError::Conflict) => Err(RpcError::new(
                RpcCode::Conflict,
                "A different message is already queued with this clientUserMessageId",
            )),
            Err(QueueAddError::Failed(error)) => Err(queue_error(thread, error)),
        }
    }

    async fn thread_queue_list(&self, agent: &impl QueueHost, params: &Value) -> RpcResult {
        let thread = required(params, "threadId")?;
        let queue = agent
            .queued_messages(thread)
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, format!("{error:#}")))?;
        queue_page(&queue, params)
    }

    async fn thread_queue_delete(&self, agent: &impl QueueHost, params: &Value) -> RpcResult {
        let thread = required(params, "threadId")?;
        let id = required(params, "queuedSubmissionId")?;
        let deleted = agent
            .queue_delete(thread, id)
            .await
            .map_err(|error| queue_error(thread, error))?;
        Ok(json!({"deleted": deleted}))
    }

    async fn thread_queue_start(&self, agent: &impl QueueHost, params: &Value) -> RpcResult {
        let thread = required(params, "threadId")?;
        let requested = params
            .get("queuedSubmissionId")
            .and_then(Value::as_str)
            .map(str::to_owned);
        if !matches!(agent.recovery_pending(thread).await, Ok(false)) {
            return Err(RpcError::new(
                RpcCode::InvalidRequest,
                "thread already has an active or pending turn",
            ));
        }
        let queue = agent
            .queued_messages(thread)
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, format!("{error:#}")))?;
        let entry = match &requested {
            Some(id) => queue.entry(id),
            None => queue.entries.first(),
        };
        let Some(entry) = entry else {
            return Err(RpcError::new(
                RpcCode::InvalidRequest,
                format!(
                    "queued submission not found: {}",
                    requested.as_deref().unwrap_or("(empty queue)")
                ),
            ));
        };
        agent
            .start_queued_now(thread, entry)
            .await
            .map(|turn_id| started_turn(&turn_id))
    }

    async fn queued_turn_start(
        &self,
        agent: &impl QueueHost,
        thread: &str,
        entry: &QueuedMessage,
    ) -> Map<String, Value> {
        let mut params = json!({
            "threadId": thread,
            "input": entry.input,
            "clientUserMessageId": entry.id,
        });
        if let Ok(Some(cwd)) = agent.queued_cwd(thread).await {
            params["cwd"] = json!(cwd);
        }
        Map::from_iter([
            (
                "id".to_owned(),
                json!(format!(
                    "{}-queue:{thread}:{}",
                    agent.provider().as_str(),
                    entry.id
                )),
            ),
            ("method".to_owned(), json!("turn/start")),
            ("params".to_owned(), params),
        ])
    }

    async fn capture_queued_start<T>(
        &self,
        client_id: u64,
        object: &Map<String, Value>,
        start: impl Future<Output = T>,
        started: impl FnOnce(&T) -> Option<String>,
    ) -> T {
        let id = object.get("id").cloned().unwrap_or(Value::Null);
        let thread = object
            .get("params")
            .and_then(|params| params.get("threadId"))
            .cloned()
            .unwrap_or(Value::Null);
        if let Err(error) = self.capture_client_request_locked(client_id, object).await {
            warn!(%thread, error = %format!("{error:#}"), "queued Claude start context was not recorded");
        }
        let outcome = start.await;
        let response = match started(&outcome) {
            Some(turn_id) => json!({"id": id, "result": started_turn(&turn_id)}),
            None => {
                json!({"id": id, "error": {"code": -32600, "message": "queued message not started"}})
            }
        };
        if let Err(error) = self.capture_turn_start_response(client_id, &response).await {
            warn!(%thread, error = %format!("{error:#}"), "queued Claude start context was not settled");
        }
        outcome
    }

    pub(super) async fn thread_queue_loop(self: Arc<Self>) {
        let claude = self
            .claude_agent()
            .filter(|_| self.serves_claude_queue())
            .map(|agent| ClaudeQueueHost {
                gateway: Arc::clone(&self),
                agent,
                client_id: 0,
            });
        let gemini = self.antigravity().map(|provider| AntigravityQueueHost {
            gateway: Arc::clone(&self),
            provider: Arc::clone(provider),
            client_id: 0,
        });
        if claude.is_none() && gemini.is_none() {
            return;
        }
        if let Some(gemini) = &gemini {
            gemini.provider.open_queue();
            self.ingest_antigravity_notification(gemini.provider.status_notification())
                .await;
        }
        let permits = Arc::new(tokio::sync::Semaphore::new(DRAIN_CONCURRENCY));
        let mut tasks = JoinSet::new();
        let mut sweep = tokio::time::interval(SWEEP_INTERVAL);
        sweep.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                threads = drain_requests(claude.as_ref()) => {
                    if let Some(host) = &claude {
                        self.spawn_queue_drains(host, threads, &permits, &mut tasks);
                    }
                }
                threads = drain_requests(gemini.as_ref()) => {
                    if let Some(host) = &gemini {
                        self.spawn_queue_drains(host, threads, &permits, &mut tasks);
                    }
                }
                _ = sweep.tick() => {
                    if let Some(host) = &claude { host.sweep_queue_drains(); }
                    if let Some(host) = &gemini { host.sweep_queue_drains(); }
                }
                Some(_) = tasks.join_next(), if !tasks.is_empty() => {}
            }
        }
    }

    fn spawn_queue_drains<H: QueueHost + Clone>(
        self: &Arc<Self>,
        host: &H,
        threads: Vec<String>,
        permits: &Arc<tokio::sync::Semaphore>,
        tasks: &mut JoinSet<()>,
    ) {
        for thread in threads {
            let (gateway, host, permits) = (Arc::clone(self), host.clone(), Arc::clone(permits));
            tasks.spawn(async move {
                loop {
                    let Ok(_permit) = permits.acquire().await else {
                        return;
                    };
                    gateway.drain_thread_queue(&host, &thread).await;
                    if !host.finish_queue_drain(&thread) {
                        return;
                    }
                }
            });
        }
    }

    async fn drain_thread_queue(&self, agent: &impl QueueHost, thread: &str) {
        loop {
            if self.is_draining() || !matches!(agent.recovery_pending(thread).await, Ok(false)) {
                return;
            }
            let head = match agent.queue_ready(thread).await {
                Ok(Some(head)) => head,
                Ok(None) => return,
                Err(error) => {
                    warn!(%thread, error = %format!("{error:#}"), "queued Claude messages are unreadable");
                    return;
                }
            };
            let object = self.queued_turn_start(agent, thread, &head).await;
            let _admission = match self.admit_request(Some("turn/start"), &object) {
                Ok(admission) => admission,
                Err(error) => {
                    self.defer_thread_queue(agent, thread, &format!("{error:#}"));
                    return;
                }
            };
            if let Err(error) = self.validate_dispatch("turn/start", &object).await {
                self.defer_thread_queue(agent, thread, &error.message);
                return;
            }
            let outcome = agent.start_next_queued(thread, &head, &object).await;
            match outcome {
                QueuedOutcome::Started(turn_id) => {
                    self.journal.runtime(
                        "queued_start",
                        json!({"provider":agent.provider().as_str(),"threadId":thread,"turnId":turn_id,"clientUserMessageId":head.id}),
                    );
                    return;
                }
                QueuedOutcome::Waiting => return,
                QueuedOutcome::Changed => {}
                QueuedOutcome::Failed { error, held } => {
                    self.journal.runtime(
                        "queued_start_failed",
                        json!({"provider":agent.provider().as_str(),"threadId":thread,"clientUserMessageId":head.id,"error":error.message}),
                    );
                    if let Some(message) = held {
                        self.alert_thread_queue_hold(
                            agent.provider(),
                            thread,
                            &error.message,
                            &message,
                        )
                        .await;
                    }
                    return;
                }
            }
        }
    }

    fn defer_thread_queue(&self, agent: &impl QueueHost, thread: &str, reason: &str) {
        if agent.defer_queue(thread, reason) {
            self.journal.runtime(
                "queued_start_deferred",
                json!({"provider":agent.provider().as_str(),"threadId":thread,"error":reason}),
            );
        }
    }

    async fn alert_thread_queue_hold(
        &self,
        provider: ConversationProvider,
        thread: &str,
        error: &str,
        message: &str,
    ) {
        self.journal.runtime(
            "queued_held",
            json!({"provider":provider.as_str(),"threadId":thread,"error":error,"hold":message}),
        );
        let title = match provider {
            ConversationProvider::Claude => "Queued Claude message paused",
            _ => "Queued Gemini message paused",
        };
        if let Err(error) = self.send_user_alert(title, message, Some(thread)).await {
            warn!(%thread, %error, "queued hold alert was not delivered");
        }
    }
}

async fn drain_requests(host: Option<&impl QueueHost>) -> Vec<String> {
    match host {
        Some(host) => host.queue_drain_requests().await,
        None => std::future::pending().await,
    }
}

fn already_started() -> RpcError {
    RpcError::new(
        RpcCode::Conflict,
        "This message already started; it cannot be queued again",
    )
}

fn queue_error(thread: &str, error: anyhow::Error) -> RpcError {
    if error.is::<QueueWriteUncertain>() {
        return RpcError::queue_change_uncertain(thread, &error);
    }
    match error.downcast::<crate::providers::claude::CapacityExceeded>() {
        Ok(capacity) => capacity.into(),
        Err(error) => queue_unread(&error),
    }
}

fn queue_unread(error: &anyhow::Error) -> RpcError {
    RpcError::new(
        RpcCode::Internal,
        format!("The queue could not be read, so nothing changed: {error:#}"),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agents::mcp::McpTokens;
    use crate::observability::journal::Journal;
    use crate::providers::claude::ClaudeNotification;
    use crate::test_support::TestGateway;
    use tokio::sync::mpsc;

    const THREAD: &str = "claude_11111111-2222-4333-8444-555555555555";

    fn claude_gateway() -> (TestGateway, mpsc::Receiver<ClaudeNotification>) {
        let gateway = TestGateway::new();
        let (sender, events) = mpsc::channel(64);
        gateway.set_claude_agent(ClaudeSupervisor::new(
            gateway.claude_settings.clone(),
            sender,
            Journal::disabled(),
            McpTokens::new(),
        ));
        (gateway, events)
    }

    fn serve_ingress(mut events: mpsc::Receiver<ClaudeNotification>) {
        tokio::spawn(async move {
            while let Some(message) = events.recv().await {
                if let ClaudeNotification::IngressBarrier(acknowledged) = message {
                    let _ = acknowledged.send(());
                }
            }
        });
    }

    fn add(id: &str) -> Value {
        json!({"threadId": THREAD, "clientUserMessageId": id,
            "input": [{"type": "text", "text": format!("queued {id}")}]})
    }

    #[tokio::test]
    async fn a_busy_conversation_returns_its_drain_instead_of_retrying_in_place() {
        let (gateway, _events) = claude_gateway();
        let agent = gateway.claude_agent().unwrap();
        agent
            .queue_add(THREAD, "m", add("m")["input"].clone())
            .await
            .unwrap();
        let _compaction = gateway.admission.admit_compaction(THREAD).unwrap();
        tokio::time::timeout(
            Duration::from_secs(5),
            gateway.drain_thread_queue(
                &ClaudeQueueHost {
                    gateway: Arc::clone(&gateway),
                    agent: Arc::clone(&agent),
                    client_id: 0,
                },
                THREAD,
            ),
        )
        .await
        .expect("a busy conversation releases its drain permit");
        assert!(
            !agent.defer_queue(
                THREAD,
                "This conversation has a pending command; retry after it finishes"
            ),
            "the drain reached admission and recorded why it deferred"
        );
        assert_eq!(
            agent.queued_messages(THREAD).await.unwrap().entries.len(),
            1
        );
    }

    #[tokio::test]
    async fn the_queue_is_advertised_and_accepts_adds_only_while_its_drains_can_run() {
        let (gateway, events) = claude_gateway();
        drop(events);
        gateway.open_claude_queue().await;
        let unsupported = |error: RpcError| {
            assert_eq!(error.code, RpcCode::MethodNotFound, "{error:?}");
            assert_eq!(error.kind(), Some("queueUnsupported"));
        };
        unsupported(
            gateway
                .thread_queue_rpc("thread/queue/add", 0, &add("m"))
                .await
                .unwrap_err(),
        );
        assert_eq!(
            crate::gateway::tests::host_info_reply(&gateway).await["result"]["claudeQueue"],
            false,
            "a gateway whose notification ingress never started does not advertise the queue"
        );

        let (gateway, events) = claude_gateway();
        unsupported(
            gateway
                .thread_queue_rpc("thread/queue/add", 0, &add("m"))
                .await
                .unwrap_err(),
        );
        serve_ingress(events);
        gateway.open_claude_queue().await;
        assert_eq!(
            crate::gateway::tests::host_info_reply(&gateway).await["result"]["claudeQueue"],
            true
        );
        gateway
            .thread_queue_rpc("thread/queue/add", 0, &add("m"))
            .await
            .unwrap();
        assert_eq!(
            gateway
                .claude_agent()
                .unwrap()
                .queued_messages(THREAD)
                .await
                .unwrap()
                .entries
                .len(),
            1
        );
    }

    #[tokio::test]
    async fn an_unreadable_queue_refuses_an_add_definitely() {
        let (gateway, events) = claude_gateway();
        serve_ingress(events);
        gateway.open_claude_queue().await;
        let file =
            crate::providers::queued_messages::path(&gateway.claude_settings.claude_home, THREAD);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(
            &file,
            json!({"version": 2, "threadId": THREAD, "entries": []}).to_string(),
        )
        .unwrap();
        let error = gateway
            .thread_queue_rpc("thread/queue/add", 0, &add("m"))
            .await
            .unwrap_err();
        assert_eq!(error.code, RpcCode::Internal, "{error:?}");
        assert_eq!(
            error.kind(),
            None,
            "nothing was written, so nothing is uncertain"
        );
        let error = gateway
            .thread_queue_rpc(
                "thread/queue/delete",
                0,
                &json!({"threadId": THREAD, "queuedSubmissionId": "m"}),
            )
            .await
            .unwrap_err();
        assert_eq!(error.code, RpcCode::Internal, "{error:?}");
        assert_eq!(error.kind(), None);
    }
}
