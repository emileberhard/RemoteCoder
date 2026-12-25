use super::agent_jobs_codex::NativeInputFact;
use super::control::{active_turn_in, is_unmaterialized_turns_error};
use super::execution::TurnLookup;
use super::{ActiveTasksLiveActivitySnapshot, ApnsSend, ENDED_TURN_LOOKUP_PAGE_SIZE, Gateway};
use crate::gateway::turn_state::{
    active_tasks_live_activity_snapshot, complete_tracked_turn, ended_turn_status,
    is_other_turn_terminal_on_thread, is_terminal_turn_for_pending, terminal_turn_status,
};
use crate::notifications::history::NotificationOrigin;
use crate::notifications::should_store_notification_method;
use crate::providers::codex::daemon::CodexWebSocket;
use crate::runtime::rpc::{RpcClient, ThreadNotFound};
use crate::time::unix_seconds;
use crate::turns::{ActiveTurn, PendingTurnStart, TurnKey, is_durable_codex_thread};
use anyhow::{Context, Result, anyhow, bail, ensure};
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{FutureExt, SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::future::Future;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::oneshot;
use tokio::task::{JoinError, JoinSet};
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::{Error as UpstreamError, Message as UpstreamMessage};
use tracing::{info, warn};

const QUEUED_SUCCESSOR_WAIT: Duration = Duration::from_secs(30);
const OBSERVER_IDLE_RECHECK: Duration = Duration::from_secs(5);
const OBSERVER_TOOL_REPLIES: usize = 64;
const OBSERVER_DEFERRED_BYTES: usize = 32 * 1024 * 1024;

enum Observed {
    Turn(ActiveTurn),
    QueuedSuccessor { deadline: Instant },
}

struct ThreadObservation {
    thread_id: String,
    observed: Observed,
}

impl ThreadObservation {
    fn turn(turn: ActiveTurn) -> Self {
        Self {
            thread_id: turn.thread_id.clone(),
            observed: Observed::Turn(turn),
        }
    }

    fn queued_successor(thread_id: String) -> Self {
        Self {
            thread_id,
            observed: Observed::QueuedSuccessor {
                deadline: Instant::now() + QUEUED_SUCCESSOR_WAIT,
            },
        }
    }
}

struct ResumeVerdict {
    finish: Option<String>,
    adopt: Option<(String, Vec<String>)>,
    lookup: &'static str,
}

#[derive(Default)]
struct TurnPage {
    newest_first: Vec<Value>,
    next_cursor: Option<String>,
}

impl TurnPage {
    fn parse(page: &Value) -> Result<Self> {
        let newest_first = page
            .get("data")
            .and_then(Value::as_array)
            .context("turn page has no data array")?;
        ensure!(
            newest_first.len() <= ENDED_TURN_LOOKUP_PAGE_SIZE as usize + 1,
            "turn page exceeds its requested bound"
        );
        Ok(Self {
            newest_first: newest_first.clone(),
            next_cursor: page
                .get("nextCursor")
                .and_then(Value::as_str)
                .map(str::to_owned),
        })
    }

    fn find(&self, turn_id: &str) -> Option<&Value> {
        self.newest_first
            .iter()
            .find(|turn| turn["id"].as_str() == Some(turn_id))
    }

    fn running(&self, thread_id: &str) -> Result<Option<String>> {
        Ok(active_turn_in(thread_id, &self.newest_first)?.map(|turn| turn.turn_id))
    }
}

fn newest_turns_page() -> Value {
    json!({
        "limit": ENDED_TURN_LOOKUP_PAGE_SIZE,
        "sortDirection": "desc",
        "itemsView": "notLoaded",
    })
}

struct Frame {
    raw: String,
    message: Option<Value>,
}

impl Frame {
    fn is_stored_notification(&self) -> bool {
        self.message.as_ref().is_some_and(|message| {
            message.get("id").is_none()
                && message
                    .get("method")
                    .and_then(Value::as_str)
                    .is_some_and(should_store_notification_method)
        })
    }
}

struct ObserverConnection {
    sink: SplitSink<CodexWebSocket, UpstreamMessage>,
    stream: SplitStream<CodexWebSocket>,
    tool_replies: JoinSet<Result<String>>,
    deferred: VecDeque<Frame>,
    deferred_bytes: usize,
}

impl ObserverConnection {
    fn new(
        sink: SplitSink<CodexWebSocket, UpstreamMessage>,
        stream: SplitStream<CodexWebSocket>,
    ) -> Self {
        Self {
            sink,
            stream,
            tool_replies: JoinSet::new(),
            deferred: VecDeque::new(),
            deferred_bytes: 0,
        }
    }

    async fn next_frame(&mut self, gateway: &Arc<Gateway>) -> Result<Option<Frame>> {
        if let Some(frame) = self.deferred.pop_front() {
            self.deferred_bytes -= frame.raw.len();
            return Ok(Some(frame));
        }
        tokio::select! {
            reply = self.tool_replies.join_next(), if !self.tool_replies.is_empty() => {
                self.send_tool_reply(reply).await?;
                Ok(None)
            }
            frame = tokio::time::timeout(OBSERVER_IDLE_RECHECK, self.stream.next()) => match frame {
                Err(_) => Ok(None),
                Ok(frame) => self.receive(gateway, frame),
            },
        }
    }

    async fn during<T>(
        &mut self,
        gateway: &Arc<Gateway>,
        work: impl Future<Output = Result<T>>,
    ) -> Result<T> {
        let mut work = std::pin::pin!(work);
        loop {
            tokio::select! {
                result = &mut work => return result,
                reply = self.tool_replies.join_next(), if !self.tool_replies.is_empty() => {
                    self.send_tool_reply(reply).await?;
                }
                frame = self.stream.next() => {
                    if let Some(frame) = self.receive(gateway, frame)?
                        && frame.is_stored_notification()
                    {
                        ensure!(
                            self.deferred_bytes + frame.raw.len() <= OBSERVER_DEFERRED_BYTES,
                            "observer frames received during evidence reads exceed their bound"
                        );
                        self.deferred_bytes += frame.raw.len();
                        self.deferred.push_back(frame);
                    }
                }
            }
        }
    }

    fn receive(
        &mut self,
        gateway: &Arc<Gateway>,
        frame: Option<Result<UpstreamMessage, UpstreamError>>,
    ) -> Result<Option<Frame>> {
        let frame = frame
            .context("observer Codex stream ended")?
            .context("observer Codex receive failed")?;
        let UpstreamMessage::Text(raw) = frame else {
            ensure!(
                !matches!(frame, UpstreamMessage::Close(_)),
                "observer Codex connection closed"
            );
            return Ok(None);
        };
        let message = serde_json::from_str::<Value>(&raw).ok();
        if let Some(call) = message
            .as_ref()
            .and_then(crate::agents::tools::codex_tool_call)
        {
            ensure!(
                self.tool_replies.len() < OBSERVER_TOOL_REPLIES,
                "observer tool response capacity exceeded"
            );
            let gateway = Arc::clone(gateway);
            self.tool_replies
                .spawn(async move { gateway.codex_tool_response(call).await });
            return Ok(None);
        }
        Ok(Some(Frame { raw, message }))
    }

    async fn send_tool_reply(
        &mut self,
        reply: Option<Result<Result<String>, JoinError>>,
    ) -> Result<()> {
        let response = reply
            .context("observer tool reply missing")?
            .context("observer tool task failed")??;
        self.sink
            .send(UpstreamMessage::Text(response))
            .await
            .context("observer tool response send failed")
    }
}

impl Gateway {
    pub(super) async fn spawn_observers_for_client(self: &Arc<Self>, client_id: u64) {
        let (turns, pending, queues) = {
            let core = self.core.lock().await;
            (
                core.turns
                    .active()
                    .filter(|turn| {
                        turn.owner_client_id == client_id
                            && is_durable_codex_thread(&turn.thread_id)
                    })
                    .cloned()
                    .collect::<Vec<_>>(),
                core.turns
                    .pending()
                    .filter(|(_, pending)| {
                        pending.context.owner_client_id == client_id
                            && is_durable_codex_thread(&pending.thread_id)
                    })
                    .map(|(key, pending)| (key.clone(), pending.clone()))
                    .collect::<Vec<_>>(),
                core.turns.observable_queue_threads(Some(client_id)),
            )
        };

        for (key, pending) in pending {
            self.spawn_pending_observer(key, pending, client_id).await;
        }
        for turn in turns {
            self.spawn_thread_observer(ThreadObservation::turn(turn), client_id)
                .await;
        }
        for thread_id in queues {
            self.spawn_thread_observer(ThreadObservation::queued_successor(thread_id), client_id)
                .await;
        }
    }

    pub(super) async fn spawn_persisted_observers(self: &Arc<Self>) {
        if self.is_draining() {
            return;
        }
        let (turns, pending, queues) = {
            let core = self.core.lock().await;
            (
                core.turns
                    .active()
                    .filter(|turn| is_durable_codex_thread(&turn.thread_id))
                    .cloned()
                    .collect::<Vec<_>>(),
                core.turns
                    .pending()
                    .filter(|(_, pending)| is_durable_codex_thread(&pending.thread_id))
                    .map(|(key, pending)| (key.clone(), pending.clone()))
                    .collect::<Vec<_>>(),
                core.turns.observable_queue_threads(None),
            )
        };
        for (key, pending) in pending {
            if self.is_draining() {
                return;
            }
            let client_id = pending.context.owner_client_id;
            self.spawn_pending_observer(key, pending, client_id).await;
        }
        for turn in turns {
            if self.is_draining() {
                return;
            }
            let client_id = turn.owner_client_id;
            self.spawn_thread_observer(ThreadObservation::turn(turn), client_id)
                .await;
        }
        for thread_id in queues {
            if self.is_draining() {
                return;
            }
            self.spawn_thread_observer(ThreadObservation::queued_successor(thread_id), 0)
                .await;
        }
    }

    pub(super) fn schedule_persisted_observer_scan(self: &Arc<Self>) {
        if self.is_draining() {
            return;
        }
        let gateway = Arc::clone(self);
        tokio::spawn(
            async move {
                if !gateway.is_draining() {
                    gateway.spawn_persisted_observers().await;
                }
            }
            .boxed(),
        );
    }

    async fn spawn_thread_observer(
        self: &Arc<Self>,
        observation: ThreadObservation,
        client_id: u64,
    ) {
        let thread_id = observation.thread_id.clone();
        let (start_tx, start_rx) = oneshot::channel();
        let mut tasks = self.observer_tasks.lock().await;
        tasks.retain(|_, task| !task.is_finished());
        if tasks.contains_key(&thread_id) {
            return;
        }
        let gateway = Arc::clone(self);
        let task_thread_id = thread_id.clone();
        let task = tokio::spawn(async move {
            let _ = start_rx.await;
            gateway.observe_thread(observation).await;
            gateway.observer_tasks.lock().await.remove(&task_thread_id);
            gateway.schedule_persisted_observer_scan();
        });
        tasks.insert(thread_id.clone(), task);
        drop(tasks);
        let _ = start_tx.send(());
        info!(client_id, %thread_id, "Codex completion observer started");
    }

    async fn spawn_pending_observer(
        self: &Arc<Self>,
        key: String,
        pending: PendingTurnStart,
        client_id: u64,
    ) {
        let thread_id = pending.thread_id.clone();
        let (start_tx, start_rx) = oneshot::channel();
        let mut tasks = self.observer_tasks.lock().await;
        tasks.retain(|_, task| !task.is_finished());
        if tasks.contains_key(&thread_id) {
            return;
        }
        let gateway = Arc::clone(self);
        let task_thread_id = thread_id.clone();
        let task = tokio::spawn(async move {
            let _ = start_rx.await;
            let retry = match gateway.reconcile_pending_turn(&key, &pending).await {
                Ok(Some(turn)) => {
                    gateway.observe_thread(ThreadObservation::turn(turn)).await;
                    false
                }
                Ok(None) => false,
                Err(error) => {
                    warn!(
                        thread_id = pending.thread_id,
                        %error,
                        "failed to reconcile pending turn"
                    );
                    true
                }
            };
            if retry {
                tokio::time::sleep(Duration::from_secs(5)).await;
            }
            gateway.observer_tasks.lock().await.remove(&task_thread_id);
            gateway.schedule_persisted_observer_scan();
        });
        tasks.insert(thread_id.clone(), task);
        drop(tasks);
        let _ = start_tx.send(());
        info!(client_id, %thread_id, "pending Codex turn reconciliation started");
    }

    pub(super) async fn reconcile_pending_turn(
        self: &Arc<Self>,
        key: &str,
        pending: &PendingTurnStart,
    ) -> Result<Option<ActiveTurn>> {
        let acceptance = match &pending.client_user_message_id {
            Some(input) => {
                self.job_read_codex_acceptance(&pending.thread_id, input)
                    .await?
            }
            None => None,
        };
        if let Some(accepted) = &acceptance
            && !accepted.has(NativeInputFact::Recorded)
            && !accepted.has(NativeInputFact::Terminal)
        {
            let changed = self.core.lock().await.turns.bind_pending_acceptance(
                key,
                &accepted.turn_id,
                unix_seconds(),
            );
            if changed {
                self.commit_turn_state().await?;
            }
            return Err(anyhow!(
                "the native owner retains accepted input before its user item; reconciliation remains pending"
            ));
        }
        let status = match self
            .call_control(
                "thread/read",
                json!({ "threadId": pending.thread_id, "includeTurns": false }),
            )
            .await
        {
            Ok(read) => read
                .pointer("/thread/status/type")
                .and_then(Value::as_str)
                .map(str::to_owned)
                .context("pending thread/read omitted thread status")?,
            Err(error) if error.is::<ThreadNotFound>() => {
                ensure!(
                    pending.client_user_message_id.is_none(),
                    "identified pending input has no proven native rejection: {error}"
                );
                self.remove_pending_turn_if_matches(key, pending).await?;
                return Ok(None);
            }
            Err(error) => return Err(error),
        };
        ensure!(
            matches!(status.as_str(), "active" | "idle" | "notLoaded"),
            "pending thread/read returned unresolved thread status {status}"
        );
        let page = self.newest_turns(&pending.thread_id).await?;
        let running = page.running(&pending.thread_id)?;
        ensure!(
            running.is_some() == (status == "active"),
            "pending thread status {status} disagrees with its newest turn page"
        );
        let Some(turn_id) = running else {
            let accepted_terminal = match &acceptance {
                Some(accepted) if accepted.has(NativeInputFact::Terminal) => self
                    .exact_turn(&pending.thread_id, &accepted.turn_id, &page)
                    .await?
                    .0
                    .filter(|turn| terminal_turn_status(turn).is_some()),
                _ => None,
            };
            let terminal = accepted_terminal.or_else(|| {
                page.newest_first
                    .iter()
                    .take_while(|turn| {
                        pending.previous_turn_id.is_none()
                            || turn["id"].as_str() != pending.previous_turn_id.as_deref()
                    })
                    .find(|turn| is_terminal_turn_for_pending(turn, pending))
                    .cloned()
            });
            match terminal {
                Some(turn) => {
                    self.record_recovered_terminal_turn(key, pending, &turn)
                        .await?
                }
                None => {
                    ensure!(
                        pending.client_user_message_id.is_none(),
                        "identified pending input has no positive terminal evidence"
                    );
                    self.remove_pending_turn_if_matches(key, pending).await?;
                }
            }
            return Ok(None);
        };
        if pending.client_user_message_id.is_some()
            && !acceptance
                .as_ref()
                .is_some_and(|accepted| accepted.turn_id == turn_id)
        {
            let user_messages = self
                .running_turn_user_messages(&pending.thread_id, &turn_id)
                .await?;
            return self
                .adopt_running_turn(&pending.thread_id, &turn_id, &user_messages)
                .await;
        }
        if pending.previous_turn_id.as_deref() == Some(turn_id.as_str()) {
            self.remove_pending_turn_if_matches(key, pending).await?;
            return Ok(self
                .core
                .lock()
                .await
                .turns
                .active_turn(&TurnKey::new(&pending.thread_id, &turn_id))
                .cloned());
        }
        let now = unix_seconds();
        let started_at = page
            .find(&turn_id)
            .and_then(|turn| turn["startedAt"].as_f64())
            .unwrap_or(now);
        let turn = {
            let mut core = self.core.lock().await;
            let Some(recovered) = core.turns.take_pending_matching(key, pending) else {
                return Ok(core.turns.active_on_thread(&pending.thread_id).cloned());
            };
            let turn_key = TurnKey::new(&recovered.thread_id, &turn_id);
            core.turns
                .start_from_pending(recovered, &turn_id, now, Some(started_at));
            core.turns.active_turn(&turn_key).cloned()
        };
        self.commit_turn_state().await?;
        self.refresh_live_activity().await;
        Ok(turn)
    }

    pub(super) async fn record_recovered_terminal_turn(
        self: &Arc<Self>,
        key: &str,
        pending: &PendingTurnStart,
        turn: &Value,
    ) -> Result<()> {
        let turn_id = turn
            .get("id")
            .and_then(Value::as_str)
            .map(str::to_owned)
            .context("recovered terminal turn has no id")?;
        let final_message = match self.newest_turn_summary(&pending.thread_id, &turn_id).await {
            Ok(items) => items.into_iter().flatten().find(|item| {
                item["type"] == "agentMessage"
                    && (item["phase"].is_null() || item["phase"] == "final_answer")
            }),
            Err(error) => {
                warn!(
                    thread_id = pending.thread_id,
                    turn_id,
                    %error,
                    "recovered terminal turn settles without its final message preview"
                );
                None
            }
        };
        let thread_id = {
            let mut core = self.core.lock().await;
            let Some(recovered) = core.turns.take_pending_matching(key, pending) else {
                return Ok(());
            };
            let thread_id = recovered.thread_id.clone();
            core.turns.start_from_pending(
                recovered,
                &turn_id,
                unix_seconds(),
                turn.get("startedAt").and_then(Value::as_f64),
            );
            thread_id
        };
        self.commit_turn_state().await?;

        if let Some(item) = final_message {
            self.record_agent_notification(
                &serde_json::to_string(&json!({
                    "method": "item/completed",
                    "params": {
                        "threadId": thread_id,
                        "turnId": turn_id,
                        "item": item,
                    }
                }))?,
                NotificationOrigin::Gateway,
            )
            .await;
        }
        self.record_agent_notification(
            &serde_json::to_string(&json!({
                "method": "turn/completed",
                "params": {
                    "threadId": thread_id,
                    "turn": turn,
                }
            }))?,
            NotificationOrigin::Gateway,
        )
        .await;
        Ok(())
    }

    async fn newest_turns(&self, thread_id: &str) -> Result<TurnPage> {
        let mut params = newest_turns_page();
        params["threadId"] = json!(thread_id);
        match self.call_control("thread/turns/list", params).await {
            Ok(page) => TurnPage::parse(&page),
            Err(error) if is_unmaterialized_turns_error(thread_id, &error) => {
                Ok(TurnPage::default())
            }
            Err(error) => Err(error),
        }
    }

    async fn exact_turn(
        &self,
        thread_id: &str,
        turn_id: &str,
        page: &TurnPage,
    ) -> Result<(Option<Value>, &'static str)> {
        if let Some(turn) = page.find(turn_id) {
            return Ok((Some(turn.clone()), "page"));
        }
        let Some(cursor) = page.next_cursor.clone() else {
            return Ok((None, "absent"));
        };
        Ok(
            match self
                .lookup_codex_turn(thread_id, turn_id, Some(cursor))
                .await?
            {
                TurnLookup::Found(turn) => (Some(turn), "found"),
                TurnLookup::Absent => (None, "absent"),
                TurnLookup::CursorRepeated => (None, "cursorRepeated"),
                TurnLookup::LimitReached => (None, "limit"),
            },
        )
    }

    async fn newest_turn_summary(
        &self,
        thread_id: &str,
        turn_id: &str,
    ) -> Result<Option<Vec<Value>>> {
        let mut reader = RpcClient::connect(&self.codex).await?;
        let page: Value = reader
            .request(
                "thread/turns/list",
                json!({
                    "threadId": thread_id,
                    "limit": 1,
                    "sortDirection": "desc",
                    "itemsView": "summary",
                }),
            )
            .await?;
        let newest = page
            .get("data")
            .and_then(Value::as_array)
            .context("newest turn summary has no data array")?;
        ensure!(
            newest.len() <= 1,
            "newest turn summary exceeds its requested bound"
        );
        let Some(turn) = newest
            .first()
            .filter(|turn| turn["id"].as_str() == Some(turn_id))
        else {
            return Ok(None);
        };
        turn["items"]
            .as_array()
            .cloned()
            .map(Some)
            .context("newest turn summary omitted its items")
    }

    async fn running_turn_user_messages(
        &self,
        thread_id: &str,
        turn_id: &str,
    ) -> Result<Vec<String>> {
        if !self
            .core
            .lock()
            .await
            .turns
            .needs_user_message_evidence(&TurnKey::new(thread_id, turn_id))
        {
            return Ok(Vec::new());
        }
        Ok(self
            .newest_turn_summary(thread_id, turn_id)
            .await?
            .context(
                "the running turn is no longer the newest turn; attribution remains unresolved",
            )?
            .iter()
            .filter(|item| item["type"] == "userMessage")
            .filter_map(|item| item["clientId"].as_str().map(str::to_owned))
            .collect())
    }

    pub(super) async fn remove_pending_turn_if_matches(
        &self,
        key: &str,
        expected: &PendingTurnStart,
    ) -> Result<bool> {
        let removed = {
            let mut core = self.core.lock().await;
            core.turns.take_pending_matching(key, expected).is_some()
        };
        if removed {
            self.commit_turn_state().await?;
        }
        Ok(removed)
    }

    async fn turn_is_active(&self, turn: &ActiveTurn) -> bool {
        self.core.lock().await.turns.is_active(&turn.key())
    }

    async fn turn_was_recovered_after_restart(&self, turn: &ActiveTurn) -> bool {
        self.core
            .lock()
            .await
            .recovered_turn_keys
            .contains(&turn.key())
    }

    async fn observe_thread(self: &Arc<Self>, mut observation: ThreadObservation) {
        let mut backoff = Duration::from_millis(250);
        while self.continues_observing(&mut observation).await {
            match self.observe_thread_once(&mut observation).await {
                Ok(()) => break,
                Err(error) => {
                    warn!(
                        thread_id = observation.thread_id,
                        %error,
                        "Codex completion observer disconnected"
                    );
                    tokio::time::sleep(backoff).await;
                    backoff = (backoff * 2).min(Duration::from_secs(5));
                }
            }
        }
    }

    async fn awaits_queued_successor(&self, thread_id: &str) -> bool {
        !self.is_draining()
            && self
                .core
                .lock()
                .await
                .turns
                .awaits_queued_successor(thread_id)
    }

    async fn continues_observing(&self, observation: &mut ThreadObservation) -> bool {
        let deadline = match &observation.observed {
            Observed::Turn(turn) if self.turn_is_active(turn).await => return true,
            Observed::Turn(_) => Instant::now() + QUEUED_SUCCESSOR_WAIT,
            Observed::QueuedSuccessor { deadline } => *deadline,
        };
        if !self.awaits_queued_successor(&observation.thread_id).await {
            return false;
        }
        if Instant::now() >= deadline {
            self.settle_unstarted_queue(&observation.thread_id).await;
            return false;
        }
        observation.observed = Observed::QueuedSuccessor { deadline };
        true
    }

    async fn adopt_running_turn(
        &self,
        thread_id: &str,
        turn_id: &str,
        user_messages: &[String],
    ) -> Result<Option<ActiveTurn>> {
        let key = TurnKey::new(thread_id, turn_id);
        let (adopted, live_activity) = {
            let mut core = self.core.lock().await;
            if !core.turns.is_active(&key) {
                core.turns.note_started(&key, unix_seconds());
            }
            for client_user_message_id in user_messages {
                core.turns.note_user_message(&key, client_user_message_id);
            }
            (
                core.turns.active_turn(&key).cloned(),
                active_tasks_live_activity_snapshot(&core),
            )
        };
        self.publish_turn_completion(None, live_activity).await;
        Ok(adopted)
    }

    async fn ensure_no_retained_custody(&self, turn: &ActiveTurn) -> Result<()> {
        let pending_inputs = self
            .core
            .lock()
            .await
            .turns
            .pending()
            .filter(|(_, pending)| pending.thread_id == turn.thread_id)
            .filter_map(|(_, pending)| pending.client_user_message_id.clone())
            .take(65)
            .collect::<Vec<_>>();
        ensure!(
            pending_inputs.len() <= 64,
            "pending native input evidence exceeds the reconciliation bound"
        );
        for input in pending_inputs {
            if let Some(accepted) = self
                .job_read_codex_acceptance(&turn.thread_id, &input)
                .await?
                && accepted.turn_id == turn.turn_id
                && (!accepted.has(NativeInputFact::Terminal)
                    || accepted.has(NativeInputFact::Suspended))
            {
                bail!(
                    "accepted native input retains custody while canonical execution is inactive"
                );
            }
        }
        Ok(())
    }

    async fn resume_verdict(
        &self,
        thread_id: &str,
        observed: Option<&ActiveTurn>,
        status: &str,
        page: &TurnPage,
    ) -> Result<ResumeVerdict> {
        let running = if status == "active" {
            page.running(thread_id)?
        } else {
            None
        };
        let mut verdict = ResumeVerdict {
            finish: None,
            adopt: None,
            lookup: "notNeeded",
        };
        if let Some(turn) = observed {
            if running.as_deref() == Some(turn.turn_id.as_str()) {
                return Ok(verdict);
            }
            let listed = page.find(&turn.turn_id);
            let listed_terminal = listed.and_then(terminal_turn_status);
            if listed_terminal.is_some() || running.is_some() || status != "active" {
                self.ensure_no_retained_custody(turn).await?;
                let terminal = match (listed, listed_terminal) {
                    (_, Some(terminal)) => Some(terminal.to_owned()),
                    (Some(_), None) => None,
                    (None, None) => {
                        let (found, lookup) =
                            self.exact_turn(thread_id, &turn.turn_id, page).await?;
                        verdict.lookup = lookup;
                        found
                            .as_ref()
                            .and_then(terminal_turn_status)
                            .map(str::to_owned)
                    }
                };
                if terminal.is_none() && self.turn_was_recovered_after_restart(turn).await {
                    bail!("recovered turn is temporarily inactive during restart handoff");
                }
                verdict.finish = Some(terminal.unwrap_or_else(|| "unknown".to_owned()));
            }
        }
        if let Some(running) = running {
            let user_messages = self.running_turn_user_messages(thread_id, &running).await?;
            verdict.adopt = Some((running, user_messages));
        }
        Ok(verdict)
    }

    async fn observe_thread_once(
        self: &Arc<Self>,
        observation: &mut ThreadObservation,
    ) -> Result<()> {
        let thread_id = observation.thread_id.clone();
        let websocket = self.codex.connect_ws().await?;
        let (mut sink, mut stream) = websocket.split();
        self.initialize_codex_connection(&mut sink, &mut stream)
            .await?;

        let notification_origin = NotificationOrigin::Observer {
            opened_after: self.notification_floor().await,
        };
        let resume_id = format!("observer:resume:{thread_id}");
        let mut params = json!({
            "threadId": thread_id,
            "excludeTurns": true,
            "initialTurnsPage": newest_turns_page(),
        });
        self.admit_native("thread/resume", &mut params)
            .await
            .map_err(|error| super::external_providers::admission_failure(&error))?;
        let resume = json!({
            "jsonrpc": "2.0",
            "id": resume_id,
            "method": "thread/resume",
            "params": params
        });
        sink.send(UpstreamMessage::Text(serde_json::to_string(&resume)?))
            .await
            .context("observer thread/resume send failed")?;

        let mut connection = ObserverConnection::new(sink, stream);
        loop {
            if !self.continues_observing(observation).await {
                self.unsubscribe_observer(&mut connection.sink, &thread_id)
                    .await?;
                return Ok(());
            }
            let Some(frame) = connection.next_frame(self).await? else {
                continue;
            };
            let Some(message) = frame.message else {
                continue;
            };

            if message.get("id").and_then(Value::as_str) == Some(&resume_id) {
                if let Some(error) = message.get("error") {
                    bail!("observer thread/resume failed: {error}");
                }
                let status = message
                    .pointer("/result/thread/status/type")
                    .and_then(Value::as_str)
                    .context("observer thread/resume omitted thread status")?;
                let page = TurnPage::parse(
                    message
                        .pointer("/result/initialTurnsPage")
                        .context("observer thread/resume omitted its initial turn page")?,
                )?;
                let observed = match &observation.observed {
                    Observed::Turn(turn) => Some(turn.clone()),
                    Observed::QueuedSuccessor { .. } => None,
                };
                let verdict = connection
                    .during(
                        self,
                        self.resume_verdict(&thread_id, observed.as_ref(), status, &page),
                    )
                    .await?;
                self.journal.runtime(
                    "observer_resume",
                    json!({
                        "threadId": thread_id,
                        "turnId": observed.as_ref().map(|turn| turn.turn_id.as_str()),
                        "threadStatus": status,
                        "turnRows": page.newest_first.len(),
                        "responseBytes": frame.raw.len(),
                        "lookup": verdict.lookup,
                        "finished": verdict.finish,
                        "adoptedTurnId": verdict.adopt.as_ref().map(|(turn, _)| turn),
                        "userMessages": verdict.adopt.as_ref().map(|(_, messages)| messages.len()),
                    }),
                );
                if let (Some(turn), Some(status)) = (&observed, &verdict.finish) {
                    self.finish_observed_turn(turn, status).await;
                }
                if let Some((turn_id, user_messages)) = verdict.adopt
                    && let Some(turn) = self
                        .adopt_running_turn(&thread_id, &turn_id, &user_messages)
                        .await?
                {
                    observation.observed = Observed::Turn(turn);
                }
                continue;
            }

            if message.get("method").is_some() {
                self.record_agent_notification(&frame.raw, notification_origin)
                    .await;
            }
            if let Some(started) = started_turn_on_thread(&message, &thread_id) {
                let turn = self
                    .core
                    .lock()
                    .await
                    .turns
                    .active_turn(&TurnKey::new(&thread_id, started))
                    .cloned();
                if let Some(turn) = turn {
                    observation.observed = Observed::Turn(turn);
                }
                continue;
            }
            if let Observed::Turn(turn) = &observation.observed
                && is_other_turn_terminal_on_thread(&message, turn)
            {
                if self.turn_was_recovered_after_restart(turn).await {
                    bail!("observed another terminal turn while restart recovery remains active");
                }
                self.finish_observed_turn(turn, "unknown").await;
            }
        }
    }

    async fn finish_observed_turn(self: &Arc<Self>, turn: &ActiveTurn, status: &str) {
        let hold_queue = !self.is_draining();
        let (send, live_activity, compact) = {
            let mut core = self.core.lock().await;
            core.recovered_turn_keys.remove(&turn.key());
            complete_tracked_turn(&mut core, turn, status, hold_queue)
        };
        self.end_turn_tools(&turn.key());
        self.publish_turn_completion(send, live_activity).await;
        if compact {
            self.schedule_requested_compaction(turn.key());
        }
    }

    pub(super) async fn finish_turns_the_app_server_ended(
        self: &Arc<Self>,
        thread_id: &str,
        tracked: Vec<ActiveTurn>,
    ) -> Result<()> {
        let response = self
            .call_control(
                "thread/turns/list",
                json!({
                    "threadId": thread_id,
                    "limit": ENDED_TURN_LOOKUP_PAGE_SIZE,
                    "sortDirection": "desc",
                    "itemsView": "notLoaded",
                }),
            )
            .await?;
        let newest_first = response
            .get("data")
            .and_then(Value::as_array)
            .context("thread/turns/list returned no turn page")?;
        for turn in tracked {
            let Some(status) = ended_turn_status(newest_first, &turn.turn_id) else {
                continue;
            };
            let (send, live_activity, compact) = {
                let mut core = self.core.lock().await;
                let key = turn.key();
                if self.is_draining()
                    || !core.turns.is_active(&key)
                    || core.recovered_turn_keys.contains(&key)
                {
                    continue;
                }
                let (mut send, snapshot, compact) =
                    complete_tracked_turn(&mut core, &turn, status, true);
                if let Some(send) = &mut send
                    && self.is_conversation_in_live_voice(&turn.thread_id)
                {
                    send.kind = super::AlertKind::TurnCompletionInVoice;
                }
                (send, snapshot, compact)
            };
            info!(
                thread_id = turn.thread_id,
                turn_id = turn.turn_id,
                status,
                "finished a tracked turn the app-server reported as ended"
            );
            self.end_turn_tools(&turn.key());
            self.publish_turn_completion(send, live_activity).await;
            if compact {
                self.schedule_requested_compaction(turn.key());
            }
        }
        Ok(())
    }

    async fn publish_turn_completion(
        &self,
        send: Option<ApnsSend>,
        live_activity: ActiveTasksLiveActivitySnapshot,
    ) {
        if let Err(error) = self.commit_turn_state().await {
            warn!(%error, "failed to persist reconciled turn state");
        }
        if let Some(send) = send
            && let Some(tx) = self.apns_completion_tx.lock().await.clone()
        {
            let _ = tx.try_send(send);
        }
        self.publish_live_activity(live_activity).await;
    }

    async fn unsubscribe_observer(
        &self,
        sink: &mut SplitSink<CodexWebSocket, UpstreamMessage>,
        thread_id: &str,
    ) -> Result<()> {
        let request = json!({
            "jsonrpc": "2.0",
            "id": format!("observer:unsubscribe:{thread_id}"),
            "method": "thread/unsubscribe",
            "params": { "threadId": thread_id }
        });
        sink.send(UpstreamMessage::Text(serde_json::to_string(&request)?))
            .await
            .context("observer thread/unsubscribe send failed")
    }
}

fn started_turn_on_thread<'a>(message: &'a Value, thread_id: &str) -> Option<&'a str> {
    if message.get("method").and_then(Value::as_str) != Some("turn/started")
        || message.pointer("/params/threadId").and_then(Value::as_str) != Some(thread_id)
    {
        return None;
    }
    message.pointer("/params/turn/id").and_then(Value::as_str)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{FakeControl, TestGateway, answer_isolated_reads};
    use crate::turns::{PromptContext, QueuedSubmission};

    #[tokio::test]
    async fn accepted_input_keeps_durable_custody_before_its_user_item() {
        let directory = tempfile::tempdir().unwrap();
        let gateway = TestGateway::with_native_runtime(directory.path());
        let thread = "e1741c43-3d9a-4448-9f4a-3c7e5906e852";
        let pending = PendingTurnStart {
            thread_id: thread.to_owned(),
            client_user_message_id: Some("identified-input".to_owned()),
            previous_turn_id: None,
            context: PromptContext {
                compaction: false,
                preview: "Keep this input".to_owned(),
                cwd: Some("/repo".to_owned()),
                owner_client_id: 42,
            },
            created_at_unix_seconds: 1.0,
        };
        gateway
            .core
            .lock()
            .await
            .turns
            .insert_pending("pending".into(), pending.clone());
        gateway.commit_turn_state().await.unwrap();
        let restored = TestGateway::with_native_runtime(directory.path());
        restored.load_turn_state().await.unwrap();
        let mut control = FakeControl::attach(&restored, 1).await.requests;
        let owner = restored.clone();
        let responder = tokio::spawn(async move {
            let request: Value = serde_json::from_str(&control.recv().await.unwrap()).unwrap();
            assert_eq!(request["method"], "thread/input/acceptance/read");
            assert_eq!(request["params"]["clientUserMessageId"], "identified-input");
            owner
                .handle_control_text(
                    json!({"id":request["id"],"result":{"acceptance":{
                        "turnId":"reserved-turn",
                        "rootTurnId":"reserved-turn",
                        "fingerprint":"a".repeat(64),
                        "facts":[],
                    }}})
                    .to_string(),
                    NotificationOrigin::Control { opened_after: 0 },
                )
                .await;
        });
        assert!(
            restored
                .reconcile_pending_turn("pending", &pending)
                .await
                .is_err()
        );
        responder.await.unwrap();
        let again = TestGateway::with_native_runtime(directory.path());
        again.load_turn_state().await.unwrap();
        {
            let core = again.core.lock().await;
            assert_eq!(core.turns.pending_start("pending"), Some(&pending));
            let active = core
                .turns
                .active_turn(&TurnKey::new(thread, "reserved-turn"))
                .unwrap();
            assert_eq!(active.owner_client_id, 42);
        }
        again.capture_agent_message(&json!({
            "method":"item/completed","params":{
                "threadId":thread,"turnId":"reserved-turn","item":{
                    "type":"userMessage","id":"user-item","clientId":"identified-input","content":[]
                }
            }
        })).await;
        assert!(
            again
                .core
                .lock()
                .await
                .turns
                .pending_start("pending")
                .is_none()
        );
    }

    #[tokio::test]
    async fn adoption_attributes_an_already_active_restored_queued_turn() {
        let directory = tempfile::tempdir().unwrap();
        let gateway = TestGateway::with_native_runtime(directory.path());
        let thread = "e1741c43-3d9a-4448-9f4a-3c7e5906e852";
        let key = TurnKey::new(thread, "queued");
        {
            let mut core = gateway.core.lock().await;
            core.turns
                .enqueue(thread, queued_submission("q1", "Queued work", 12))
                .unwrap();
            core.turns.note_started(&key, 2.0);
        }
        gateway.commit_turn_state().await.unwrap();
        let restored = TestGateway::with_native_runtime(directory.path());
        restored.load_turn_state().await.unwrap();
        let turn = restored
            .adopt_running_turn(thread, "queued", &["q1".to_owned()])
            .await
            .unwrap()
            .unwrap();
        assert_eq!(turn.owner_client_id, 12);
        let core = restored.core.lock().await;
        let context = core.turns.context(&key).unwrap();
        assert_eq!(context.prompt_preview, "Queued work");
        assert_eq!(context.cwd.as_deref(), Some("/repo"));
        assert!(!context.awaiting_attribution);
        assert!(core.turns.durable().queued_submissions.is_empty());
    }

    #[tokio::test]
    async fn an_active_thread_without_the_tracked_turn_stays_unresolved() {
        let gateway = TestGateway::new();
        let mut control = FakeControl::attach(&gateway, 4).await.requests;
        let tracked = track(&gateway, "thread", "tracked").await;
        let page = TurnPage::parse(&json!({
            "data": [{"id": "older", "status": "completed"}],
            "nextCursor": "more",
        }))
        .unwrap();
        let verdict = gateway
            .resume_verdict("thread", Some(&tracked), "active", &page)
            .await
            .unwrap();
        assert!(verdict.finish.is_none());
        assert!(verdict.adopt.is_none());
        assert!(control.try_recv().is_err());
    }

    #[tokio::test]
    async fn a_turn_outside_the_first_page_finishes_with_its_exact_lookup_evidence() {
        for (lookup, finished, outcome) in [
            (
                json!({"data": [{"id": "tracked", "status": "failed"}], "nextCursor": null}),
                "failed",
                "found",
            ),
            (
                json!({"data": [{"id": "oldest", "status": "completed"}], "nextCursor": null}),
                "unknown",
                "absent",
            ),
        ] {
            let gateway = TestGateway::new();
            let mut control = FakeControl::attach(&gateway, 4).await.requests;
            let tracked = track(&gateway, "thread", "tracked").await;
            let page = TurnPage::parse(&json!({
                "data": [{"id": "newer", "status": "completed"}],
                "nextCursor": "older",
            }))
            .unwrap();
            let owner = gateway.clone();
            let responder = tokio::spawn(async move {
                let request = next_request(&mut control).await;
                assert_eq!(request["method"], "thread/turns/list");
                assert_eq!(
                    request["params"],
                    json!({
                        "threadId": "thread", "limit": 50, "sortDirection": "desc",
                        "itemsView": "notLoaded", "cursor": "older",
                    })
                );
                answer(&owner, &request, lookup).await;
            });
            let verdict = gateway
                .resume_verdict("thread", Some(&tracked), "idle", &page)
                .await
                .unwrap();
            responder.await.unwrap();
            assert_eq!(verdict.finish.as_deref(), Some(finished));
            assert_eq!(verdict.lookup, outcome);
            assert!(verdict.adopt.is_none());
        }
    }

    #[tokio::test]
    async fn another_running_turn_finishes_the_tracked_turn_and_adopts_its_queued_message() {
        for newest in ["queued", "later"] {
            let directory = tempfile::tempdir().unwrap();
            let (gateway, listener) = TestGateway::with_codex_listener(directory.path());
            let mut control = FakeControl::attach(&gateway, 4).await.requests;
            let tracked = track(&gateway, "thread", "first").await;
            gateway
                .core
                .lock()
                .await
                .turns
                .enqueue("thread", queued_submission("q1", "Queued work", 12))
                .unwrap();
            let page = TurnPage::parse(&json!({
                "data": [
                    {"id": "queued", "status": "inProgress"},
                    {"id": "first", "status": "completed"},
                ],
                "nextCursor": "older",
            }))
            .unwrap();
            let reads = tokio::spawn(answer_isolated_reads(
                listener,
                vec![summary(newest, &[user_message("q1")])],
            ));
            let verdict = gateway
                .resume_verdict("thread", Some(&tracked), "active", &page)
                .await;
            let requests = reads.await.unwrap();
            assert_eq!(
                requests[0]["params"],
                json!({"threadId": "thread", "limit": 1, "sortDirection": "desc", "itemsView": "summary"})
            );
            assert!(control.try_recv().is_err());
            if newest == "later" {
                assert!(verdict.is_err(), "attribution must stay unresolved");
                continue;
            }
            let verdict = verdict.unwrap();
            assert_eq!(verdict.finish.as_deref(), Some("completed"));
            assert_eq!(verdict.lookup, "notNeeded");
            assert_eq!(
                verdict.adopt,
                Some(("queued".to_owned(), vec!["q1".to_owned()]))
            );
        }
    }

    #[tokio::test]
    async fn identified_pending_ownership_comes_from_native_acceptance() {
        for owns in [true, false] {
            let directory = tempfile::tempdir().unwrap();
            let (gateway, listener) = TestGateway::with_codex_listener(directory.path());
            let mut control = FakeControl::attach(&gateway, 8).await.requests;
            let pending = pending_start(Some("input"), None);
            insert_pending(&gateway, &pending).await;
            let (live_activity, shown) = tokio::sync::watch::channel(Default::default());
            *gateway.apns_live_activity_tx.lock().await = Some(live_activity);
            let reads = if owns {
                Vec::new()
            } else {
                vec![summary("running", &[user_message("another")])]
            };
            let reads = tokio::spawn(answer_isolated_reads(listener, reads));
            let owner = gateway.clone();
            let responder = tokio::spawn(async move {
                let accepted = if owns { "running" } else { "earlier" };
                let request = next_request(&mut control).await;
                assert_eq!(request["method"], "thread/input/acceptance/read");
                answer(&owner, &request, acceptance(accepted, &["recorded"])).await;
                let request = next_request(&mut control).await;
                assert_eq!(request["method"], "thread/read");
                assert_eq!(request["params"]["includeTurns"], false);
                answer(&owner, &request, thread_status("active")).await;
                let request = next_request(&mut control).await;
                assert_eq!(request["method"], "thread/turns/list");
                answer(
                    &owner,
                    &request,
                    json!({"data": [{"id": "running", "status": "inProgress", "startedAt": 100}], "nextCursor": null}),
                )
                .await;
                control
            });
            let turn = gateway
                .reconcile_pending_turn("pending", &pending)
                .await
                .unwrap()
                .unwrap();
            let mut control = responder.await.unwrap();
            assert!(control.try_recv().is_err());
            assert_eq!(reads.await.unwrap().len(), usize::from(!owns));
            assert_eq!(turn.turn_id, "running");
            assert_eq!(turn.owner_client_id == 42, owns);
            if owns {
                assert_eq!(
                    shown.borrow().running,
                    std::collections::BTreeMap::from([("thread".to_owned(), 100)])
                );
            }
            assert_eq!(
                gateway
                    .core
                    .lock()
                    .await
                    .turns
                    .pending_start("pending")
                    .is_some(),
                !owns
            );
        }
    }

    #[tokio::test]
    async fn pending_recovery_keeps_the_exact_start_when_evidence_is_incomplete() {
        for (name, read, page) in [
            ("missing status", json!({"thread": {"id": "thread"}}), None),
            ("unresolved status", thread_status("systemError"), None),
            (
                "active without a running turn",
                thread_status("active"),
                Some(json!({"data": [{"id": "done", "status": "completed"}], "nextCursor": null})),
            ),
            (
                "idle with a running turn",
                thread_status("idle"),
                Some(
                    json!({"data": [{"id": "running", "status": "inProgress"}], "nextCursor": null}),
                ),
            ),
        ] {
            let gateway = TestGateway::new();
            let mut control = FakeControl::attach(&gateway, 4).await.requests;
            let pending = pending_start(None, None);
            insert_pending(&gateway, &pending).await;
            let owner = gateway.clone();
            let responder = tokio::spawn(async move {
                let request = next_request(&mut control).await;
                assert_eq!(request["method"], "thread/read");
                answer(&owner, &request, read).await;
                if let Some(page) = page {
                    let request = next_request(&mut control).await;
                    assert_eq!(request["method"], "thread/turns/list");
                    answer(&owner, &request, page).await;
                }
            });
            assert!(
                gateway
                    .reconcile_pending_turn("pending", &pending)
                    .await
                    .is_err(),
                "{name} must leave exact recovery pending"
            );
            responder.await.unwrap();
            assert_eq!(
                gateway.core.lock().await.turns.pending_start("pending"),
                Some(&pending),
                "{name} must preserve the accepted start"
            );
        }
    }

    #[tokio::test]
    async fn unidentified_pending_never_claims_a_turn_older_than_its_previous_turn() {
        let gateway = TestGateway::new();
        let mut control = FakeControl::attach(&gateway, 4).await.requests;
        let pending = pending_start(None, Some("previous"));
        insert_pending(&gateway, &pending).await;
        let owner = gateway.clone();
        let responder = tokio::spawn(async move {
            let request = next_request(&mut control).await;
            answer(&owner, &request, thread_status("idle")).await;
            let request = next_request(&mut control).await;
            answer(
                &owner,
                &request,
                json!({"data": [
                    {"id": "previous", "status": "completed"},
                    {"id": "older", "status": "completed"},
                ], "nextCursor": null}),
            )
            .await;
            control
        });
        assert!(
            gateway
                .reconcile_pending_turn("pending", &pending)
                .await
                .unwrap()
                .is_none()
        );
        assert!(responder.await.unwrap().try_recv().is_err());
        let core = gateway.core.lock().await;
        assert!(core.turns.pending_start("pending").is_none());
        assert!(
            !core
                .turns
                .completion_recorded(&TurnKey::new("thread", "older"))
        );
        assert_eq!(core.notification_history.len(), 0);
    }

    #[tokio::test]
    async fn identified_pending_records_its_accepted_terminal_turn_outside_the_first_page() {
        let gateway = TestGateway::new();
        let mut control = FakeControl::attach(&gateway, 8).await.requests;
        let pending = pending_start(Some("input"), None);
        insert_pending(&gateway, &pending).await;
        let owner = gateway.clone();
        let responder = tokio::spawn(async move {
            let request = next_request(&mut control).await;
            answer(
                &owner,
                &request,
                acceptance("accepted", &["recorded", "terminal"]),
            )
            .await;
            let request = next_request(&mut control).await;
            answer(&owner, &request, thread_status("notLoaded")).await;
            let request = next_request(&mut control).await;
            assert_eq!(request["method"], "thread/turns/list");
            answer(
                &owner,
                &request,
                json!({"data": [{"id": "newer", "status": "completed"}], "nextCursor": "older"}),
            )
            .await;
            let request = next_request(&mut control).await;
            assert_eq!(request["params"]["cursor"], "older");
            answer(
                &owner,
                &request,
                json!({"data": [{"id": "accepted", "status": "failed", "itemsView": "notLoaded", "items": []}], "nextCursor": null}),
            )
            .await;
            control
        });
        assert!(
            gateway
                .reconcile_pending_turn("pending", &pending)
                .await
                .unwrap()
                .is_none()
        );
        assert!(responder.await.unwrap().try_recv().is_err());
        let core = gateway.core.lock().await;
        assert!(core.turns.pending_start("pending").is_none());
        assert!(
            core.turns
                .completion_recorded(&TurnKey::new("thread", "accepted"))
        );
        assert_eq!(core.notification_history.len(), 1);
    }

    async fn track(gateway: &TestGateway, thread: &str, turn: &str) -> ActiveTurn {
        let key = TurnKey::new(thread, turn);
        let mut core = gateway.core.lock().await;
        core.turns.mark_active(&key, 1.0, Some(1.0), Some(42));
        core.turns.active_turn(&key).cloned().unwrap()
    }

    fn queued_submission(id: &str, preview: &str, owner: u64) -> QueuedSubmission {
        QueuedSubmission {
            client_user_message_id: id.to_owned(),
            queued_submission_id: Some(format!("native-{id}")),
            context: PromptContext {
                compaction: false,
                preview: preview.to_owned(),
                cwd: Some("/repo".to_owned()),
                owner_client_id: owner,
            },
            created_at_unix_seconds: 1.0,
        }
    }

    fn pending_start(input: Option<&str>, previous: Option<&str>) -> PendingTurnStart {
        PendingTurnStart {
            thread_id: "thread".to_owned(),
            client_user_message_id: input.map(str::to_owned),
            previous_turn_id: previous.map(str::to_owned),
            context: PromptContext {
                compaction: false,
                preview: "Pending work".to_owned(),
                cwd: Some("/repo".to_owned()),
                owner_client_id: 42,
            },
            created_at_unix_seconds: 1.0,
        }
    }

    async fn insert_pending(gateway: &TestGateway, pending: &PendingTurnStart) {
        gateway
            .core
            .lock()
            .await
            .turns
            .insert_pending("pending".into(), pending.clone());
    }

    fn acceptance(turn: &str, facts: &[&str]) -> Value {
        json!({"acceptance": {
            "turnId": turn, "rootTurnId": turn, "fingerprint": "a".repeat(64), "facts": facts,
        }})
    }

    fn summary(turn: &str, items: &[Value]) -> Value {
        json!({"data": [{"id": turn, "status": "inProgress", "itemsView": "summary", "items": items}], "nextCursor": null})
    }

    fn user_message(client_id: &str) -> Value {
        json!({"type": "userMessage", "id": "user", "clientId": client_id, "content": []})
    }

    fn thread_status(status: &str) -> Value {
        json!({"thread": {"id": "thread", "status": {"type": status}}})
    }

    async fn next_request(control: &mut tokio::sync::mpsc::Receiver<String>) -> Value {
        serde_json::from_str(&control.recv().await.unwrap()).unwrap()
    }

    async fn answer(gateway: &TestGateway, request: &Value, result: Value) {
        gateway
            .handle_control_text(
                json!({"id": request["id"], "result": result}).to_string(),
                NotificationOrigin::Control { opened_after: 0 },
            )
            .await;
    }
}
