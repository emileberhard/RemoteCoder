use super::transport::ClientFrame;
use super::{ClientTx, Gateway};
use crate::agents::jobs::execution::UnappliedStop;
use crate::notifications::history::NotificationOrigin;
use crate::notifications::{notification_thread_id, should_store_notification_method};
use crate::observability::journal::Source;
use crate::providers::antigravity::{
    Antigravity, AntigravityEvent, AntigravitySettings, SessionContext, TurnRequest,
};
use crate::providers::claude::projection::{ItemsListParams, TurnsListParams};
use crate::rpc::dispatch::AntigravityMethod;
use crate::rpc::error::RpcCode;
use crate::rpc::{RpcError, RpcResult};
use crate::wire::gateway::ConversationSettingsUpdate;
use anyhow::Result;
use serde_json::{Value, json};
use std::sync::Arc;
use tokio::sync::mpsc;
use tracing::warn;

impl Gateway {
    pub(crate) async fn install_antigravity(
        self: &Arc<Self>,
        settings: AntigravitySettings,
    ) -> Result<()> {
        let (events, receiver) = mpsc::channel(1024);
        let provider = match Antigravity::start(
            settings,
            events,
            self.mcp_tokens().clone(),
            self.tool_media.clone(),
            self.inference_router.get().cloned(),
            self.uploads().cloned(),
        )
        .await
        {
            Ok(provider) => provider,
            Err(error) => {
                let message = format!("{error:#}");
                tracing::error!(error = %message, "Antigravity could not start; Codex and Claude keep running");
                let _ = self.antigravity_setup_failure.set(message);
                return Ok(());
            }
        };
        anyhow::ensure!(
            self.antigravity.set(provider).is_ok(),
            "the Antigravity provider is already installed"
        );
        let gateway = Arc::clone(self);
        let task = tokio::spawn(
            Arc::clone(self).run_task_logged("antigravity_event_loop", async move {
                gateway.antigravity_event_loop(receiver).await
            }),
        );
        *self
            .antigravity_task
            .lock()
            .expect("Antigravity task slot poisoned") = Some(task);
        Ok(())
    }

    pub(super) fn add_antigravity_voice_feature(&self, status: &mut Value) {
        if self.control.current().is_some()
            && let Some(features) = status["features"].as_array_mut()
        {
            features.push(json!("voice"));
        }
    }

    pub(crate) fn antigravity(&self) -> Option<&Arc<Antigravity>> {
        self.antigravity.get()
    }

    pub(super) async fn stop_antigravity(&self) {
        if let Some(provider) = self.antigravity() {
            provider.shutdown().await;
        }
    }

    pub(super) async fn suspend_antigravity_for_restart(&self) {
        if let Some(provider) = self.antigravity() {
            provider.suspend_for_restart().await;
        }
    }

    pub(super) async fn recover_antigravity(&self) -> Result<()> {
        let Some(provider) = self.antigravity() else {
            return Ok(());
        };
        let pending = provider.pending_restarts();
        if pending.is_empty() {
            return Ok(());
        }
        let unstopped = self
            .jobs
            .apply_pending_stops(crate::agents::jobs::model::Provider::Antigravity)
            .await?;
        let job_socket = match self.jobs.coordination_socket() {
            Ok(socket) => match self.jobs.ensure_endpoint().await {
                Ok(()) => Some(socket),
                Err(error) => {
                    warn!(%error, "Antigravity job recovery coordinator is unavailable");
                    None
                }
            },
            Err(_) => None,
        };
        for (thread, turn) in pending {
            if let Some(UnappliedStop { reason, .. }) =
                unstopped.iter().find(|stop| stop.thread_id == thread)
            {
                warn!(thread_id = %thread, turn_id = %turn, %reason, "Antigravity turn was not resumed because its recorded Stop could not be applied");
                continue;
            }
            let context = self.antigravity_turn_context(&thread).await;
            if let Err(error) = provider
                .recover_turn(
                    thread.clone(),
                    &turn,
                    context,
                    job_socket.clone(),
                    self.listening_receiver(),
                )
                .await
            {
                warn!(thread_id = %thread, turn_id = %turn, error = %error.message, "Antigravity recovery could not be admitted");
            }
        }
        Ok(())
    }

    pub(super) async fn antigravity_turn_context(&self, thread: &str) -> SessionContext {
        use crate::providers::session_context::{
            REMOTE_CODER_CONTEXT, SPOKEN_INPUT_CONTEXT, VOICE_CALL_AGENT_CONTEXT,
            VOICE_CONTINUITY_CONTEXT,
        };

        let instructions = [
            REMOTE_CODER_CONTEXT.trim_end(),
            VOICE_CONTINUITY_CONTEXT,
            SPOKEN_INPUT_CONTEXT,
            VOICE_CALL_AGENT_CONTEXT,
        ]
        .join("\n\n");
        self.antigravity_session_context(thread, instructions).await
    }

    pub(crate) async fn antigravity_session_context(
        &self,
        thread: &str,
        mut text: String,
    ) -> SessionContext {
        let chat = self.switched_chat(thread);
        let history = match &chat {
            Some(chat) => self.carried_history(chat, thread).await,
            None => None,
        };
        let links = self
            .antigravity_session_links(chat.as_deref().unwrap_or(thread))
            .await;
        for part in history.iter().chain(&links) {
            if !text.is_empty() {
                text.push_str("\n\n");
            }
            text.push_str(part);
        }
        SessionContext {
            text,
            carries_history: history.is_some(),
        }
    }

    async fn antigravity_event_loop(self: Arc<Self>, mut events: mpsc::Receiver<AntigravityEvent>) {
        while let Some(event) = events.recv().await {
            match event {
                AntigravityEvent::Notification(message) => {
                    self.ingest_antigravity_notification(message).await;
                }
                AntigravityEvent::Journal { event, fields } => self.journal.runtime(event, fields),
                AntigravityEvent::CompletionAlert {
                    thread_id,
                    turn_id,
                    status,
                    prompt,
                    reply,
                    cwd,
                } => {
                    let during_voice = self.is_conversation_in_live_voice(&thread_id);
                    let send = super::turn_state::completion_alert(
                        &thread_id,
                        &turn_id,
                        status,
                        super::turn_state::word_preview(&prompt, 20),
                        reply
                            .map(|text| super::turn_state::word_preview(&text, 20))
                            .filter(|text| !text.is_empty()),
                        Some(cwd),
                    );
                    self.enqueue_completion_alert(send, during_voice).await;
                }
                AntigravityEvent::SessionContextUnavailable { thread_id } => self.journal.runtime(
                    "antigravity_session_context_unavailable",
                    json!({"threadId": thread_id, "missingCapability": "systemPrompt.append"}),
                ),
                AntigravityEvent::CompactionRequested(key) => {
                    self.schedule_requested_compaction(key)
                }
                AntigravityEvent::ActiveTurnsChanged => self.activity.mark_changed(),
                AntigravityEvent::QuotaChanged => {
                    if let Some(provider) = self.antigravity() {
                        self.ingest_antigravity_notification(provider.status_notification())
                            .await;
                    }
                }
            }
        }
    }

    pub(super) async fn ingest_antigravity_notification(self: &Arc<Self>, mut message: Value) {
        if message["method"] == "turn/completed"
            && let (Some(thread), Some(turn)) = (
                message["params"]["threadId"].as_str(),
                message["params"]["turn"]["id"].as_str(),
            )
        {
            self.end_turn_tools(&crate::turns::TurnKey::new(thread, turn));
        }
        self.jobs.notify_provider_event(&message);
        if message["method"] == "antigravity/status/changed" {
            self.add_antigravity_voice_feature(&mut message["params"]);
        }
        self.forward_voice_agent_notification(&message).await;
        match Box::pin(self.chat_view(&message)).await {
            super::chats::ChatView::Native => {}
            super::chats::ChatView::Drop => return,
            super::chats::ChatView::Chat(views) => {
                Box::pin(self.record_chat_views(&message, views, NotificationOrigin::Provider))
                    .await;
                return;
            }
        }
        self.project_notification(&mut message).await;
        let frame = match ClientFrame::prepare(&mut message, self.tool_media.as_ref()).await {
            Ok(frame) => frame,
            Err(error) => {
                warn!(%error, "failed to encode Antigravity notification");
                return;
            }
        };
        let method = message["method"].as_str().unwrap_or_default();
        let sequence = match frame.text() {
            Some(raw) if should_store_notification_method(method) => {
                let recorded = self
                    .record_notification_history(
                        raw,
                        notification_thread_id(&message),
                        NotificationOrigin::Provider,
                    )
                    .await;
                if message["params"]["turn"]["rcCompaction"] != true {
                    self.review.ingest(&message, recorded.is_new);
                }
                Some(recorded.sequence)
            }
            _ => None,
        };
        let frame = match frame.stamp(&message, sequence) {
            Ok(frame) => frame,
            Err(error) => {
                warn!(%error, "failed to annotate Antigravity notification");
                return;
            }
        };
        let recipients: Vec<ClientTx> = self
            .snapshot_clients()
            .into_iter()
            .filter(|client| client.antigravity)
            .collect();
        let legacy = matches!(
            method,
            "turn/started" | "turn/completed" | "antigravity/status/changed"
        )
        .then(|| {
            let mut message = message.clone();
            legacy_notification(&mut message);
            ClientFrame::encode(&message).and_then(|frame| frame.stamp(&message, sequence))
        });
        for client in &recipients {
            let delivered = match &legacy {
                Some(Ok(legacy)) if !client.antigravity_routes => legacy,
                _ => &frame,
            };
            let _ = self.deliver_or_drop(client, delivered.clone().into_command());
        }
        if let Some(payload) = frame.text() {
            self.journal_broadcast(payload, Source::Gateway, &recipients);
        }
    }

    pub(super) async fn handle_antigravity_rpc(
        self: &Arc<Self>,
        out: &ClientTx,
        method: AntigravityMethod,
        object: &serde_json::Map<String, Value>,
    ) -> Result<()> {
        let id = object.get("id").cloned().unwrap_or(Value::Null);
        let params = object.get("params").cloned().unwrap_or(Value::Null);
        let rpc_method = object.get("method").and_then(Value::as_str);
        let response = match self.antigravity() {
            _ if !out.antigravity => Err(RpcError::new(
                RpcCode::Unavailable,
                "Update RemoteCoder to open Antigravity conversations",
            )),
            Some(provider) => antigravity_rpc(
                self,
                provider,
                out,
                method,
                rpc_method.unwrap_or_default(),
                &params,
            )
            .await
            .map(|mut value| {
                project_response(method, &mut value, out.antigravity_routes);
                value
            }),
            None => match (method, self.antigravity_setup_failure.get()) {
                (AntigravityMethod::Status | AntigravityMethod::QuotaRefresh, Some(error)) => {
                    Ok(json!({
                        "enabled": true,
                        "status": "unavailable",
                        "plan": Value::Null,
                        "modelAvailable": Value::Null,
                        "error": error,
                    }))
                }
                (AntigravityMethod::Status | AntigravityMethod::QuotaRefresh, None) => {
                    Ok(json!({"enabled": false}))
                }
                (AntigravityMethod::ThreadList, None) => {
                    Ok(json!({"data": [], "nextCursor": Value::Null}))
                }
                (_, Some(error)) => Err(RpcError::new(
                    RpcCode::Unavailable,
                    format!("Antigravity could not start on this host: {error}"),
                )),
                (_, None) => Err(RpcError::new(
                    RpcCode::Unavailable,
                    "Antigravity is not set up on this host",
                )),
            },
        };
        let mut response = response;
        if matches!(
            rpc_method,
            Some("thread/read" | "thread/resume" | "thread/items/list" | "thread/turns/list")
        ) && let Some(thread) = params["threadId"].as_str()
            && let Ok(page) = &mut response
        {
            self.project_inputs(thread, page).await;
        }
        self.respond(out, id, response, rpc_method)
            .await
            .map(|_| ())
    }

    pub(crate) async fn antigravity_session_links(&self, thread_id: &str) -> Option<String> {
        match self.conversation_links(thread_id).await {
            Ok(links) => Some(links),
            Err(error) => {
                self.journal.runtime(
                    "conversation_links_unavailable",
                    json!({"threadId": thread_id, "error": format!("{error:#}")}),
                );
                None
            }
        }
    }

    pub(super) async fn antigravity_model_rows(&self, client: &ClientTx) -> Vec<Value> {
        match self.antigravity() {
            Some(provider) if client.antigravity_routes => provider.model_rows().await,
            Some(provider) if client.antigravity => provider.legacy_model_rows(),
            _ => Vec::new(),
        }
    }
}

async fn antigravity_rpc(
    gateway: &Arc<Gateway>,
    provider: &Arc<Antigravity>,
    client: &ClientTx,
    method: AntigravityMethod,
    rpc_method: &str,
    params: &Value,
) -> RpcResult {
    let field = |key: &str| params.get(key).and_then(Value::as_str).unwrap_or_default();
    match method {
        AntigravityMethod::Queue => {
            gateway
                .thread_queue_rpc(rpc_method, client.id, params)
                .await
        }
        AntigravityMethod::ChangesSummary => {
            gateway.changes_rpc("changes/summary", params.clone()).await
        }
        AntigravityMethod::ChangesCheckouts => {
            gateway
                .changes_rpc("changes/checkouts", params.clone())
                .await
        }
        AntigravityMethod::ChangesTurn => gateway.changes_rpc("changes/turn", params.clone()).await,
        AntigravityMethod::Agents => gateway.cluster_agents_rpc(rpc_method, params.clone()).await,
        AntigravityMethod::ClassifyAgents => {
            gateway
                .agent_service()
                .agents_rpc("conversation/agents/classify", params.clone())
                .await
        }
        AntigravityMethod::VisualStateRead => {
            gateway
                .visual_state_rpc("visual/state/read", params.clone())
                .await
        }
        AntigravityMethod::VisualStateWrite => {
            gateway
                .visual_state_rpc("visual/state/write", params.clone())
                .await
        }
        AntigravityMethod::Status | AntigravityMethod::QuotaRefresh => {
            if method == AntigravityMethod::QuotaRefresh && !provider.check_quota().await {
                return Err(RpcError::new(
                    RpcCode::Unavailable,
                    "Gemini usage could not be refreshed",
                ));
            }
            let mut status = provider.client_health(client.antigravity_routes);
            gateway.add_antigravity_voice_feature(&mut status);
            Ok(status)
        }
        AntigravityMethod::TurnInspect => gateway.inspect_execution(params.clone()).await,
        AntigravityMethod::VoiceStart => {
            gateway
                .voice_rpc(client.id, rpc_method, params.clone())
                .await
        }
        AntigravityMethod::ThreadList => {
            let mut page = provider.list_threads(params, gateway.hidden_from_lists())?;
            Box::pin(gateway.project_chat_list(&mut page)).await;
            Ok(page)
        }
        AntigravityMethod::ThreadStart => {
            if !client.antigravity_routes && !params["model"].is_string() {
                let mut params = if params.is_null() {
                    json!({})
                } else {
                    params.clone()
                };
                params["model"] = json!(crate::providers::antigravity::LEGACY_MODEL);
                provider.start_thread(&params).await
            } else {
                provider.start_thread(params).await
            }
        }
        AntigravityMethod::ThreadFork => {
            let source = field("threadId");
            if !params["lastTurnId"].is_null() || !params["lastItemId"].is_null() {
                return gateway.fork_chat(source, params.clone()).await;
            }
            let response = provider.fork_thread(source).await?;
            if let Some(target) = response["thread"]["id"].as_str() {
                gateway.copy_visual_state(source, target).await;
            }
            Ok(response)
        }
        AntigravityMethod::ThreadResume => provider.resume_thread(params).await,
        AntigravityMethod::ThreadRead => provider.read_thread(params).await,
        AntigravityMethod::ItemsPage => {
            let request: ItemsListParams = decode(params)?;
            provider.items_page(request).await
        }
        AntigravityMethod::TurnsPage => {
            let request: TurnsListParams = decode(params)?;
            provider.turns_page(request).await
        }
        AntigravityMethod::UpdateSettings => {
            let settings = ConversationSettingsUpdate::from_params(params.clone())
                .map_err(|error| RpcError::new(RpcCode::InvalidParams, error.to_string()))?;
            if settings.route.is_some() && !client.antigravity_routes {
                return Err(RpcError::new(
                    RpcCode::InvalidParams,
                    "Update RemoteCoder to set Antigravity routes",
                ));
            }
            let route = settings.route.clone();
            if let Some(route) = &route {
                gateway
                    .set_conversation_route(&settings.thread_id, route.clone())
                    .await?;
            }
            let mut result = if settings.model.is_empty() {
                json!({"status": "applied"})
            } else {
                let thread = settings.thread_id.clone();
                let result = provider.update_settings(settings).await?;
                if gateway.voice.with_conversation(&thread, |_| ()).is_some()
                    && let Ok((model, effort)) = provider.recorded_selection(&thread).await
                {
                    gateway.voice.with_conversation(&thread, |session| {
                        session.model = model;
                        session.effort = effort;
                    });
                }
                result
            };
            if let Some(route) = route {
                result["route"] = json!(route);
            }
            Ok(result)
        }
        AntigravityMethod::TurnStart => {
            let mut request = TurnRequest::from_params(params)?;
            request.session_context = gateway.antigravity_turn_context(&request.thread_id).await;
            provider
                .start_turn(request, |thread, turn| {
                    gateway
                        .device_tools
                        .record_turn_driver(client.id, thread, turn);
                })
                .await
        }
        AntigravityMethod::TurnSteer => {
            let turn = field("expectedTurnId");
            if turn.is_empty() {
                return Err(RpcError::new(
                    RpcCode::InvalidParams,
                    "expectedTurnId is required",
                ));
            }
            provider
                .steer(turn, TurnRequest::from_params(params)?)
                .await
        }
        AntigravityMethod::CompactStart => {
            gateway
                .antigravity_compact_start(params.clone(), None)
                .await
        }
        AntigravityMethod::Rename => gateway.rename_thread(params).await,
        AntigravityMethod::RegenerateTitle => gateway.regenerate_title_rpc(params).await,
        AntigravityMethod::TurnInterrupt => {
            let (thread_id, turn_id) = (field("threadId"), field("turnId"));
            if thread_id.is_empty() || turn_id.is_empty() {
                return Err(RpcError::new(
                    RpcCode::InvalidParams,
                    "threadId and turnId are required",
                ));
            }
            provider.interrupt(thread_id, turn_id).await?;
            gateway.stop_waits(thread_id).await;
            Ok(json!({}))
        }
    }
}

pub(super) fn legacy_notification(message: &mut Value) {
    if matches!(
        message["method"].as_str(),
        Some("turn/started" | "turn/completed")
    ) && message["params"]["threadId"]
        .as_str()
        .is_some_and(crate::providers::antigravity::is_antigravity_thread_id)
    {
        remove_field(&mut message["params"]["turn"], "rcInferenceRoute");
    }
}

fn project_response(method: AntigravityMethod, value: &mut Value, routes: bool) {
    match method {
        AntigravityMethod::ThreadStart
        | AntigravityMethod::ThreadFork
        | AntigravityMethod::ThreadResume
        | AntigravityMethod::ThreadRead => {
            project_thread(value, routes);
            project_thread(&mut value["thread"], routes);
            if !routes && let Some(turns) = value["thread"]["turns"].as_array_mut() {
                for turn in turns {
                    remove_field(turn, "rcInferenceRoute");
                }
            }
        }
        AntigravityMethod::ThreadList => {
            if let Some(threads) = value["data"].as_array_mut() {
                for thread in threads {
                    project_thread(thread, routes);
                }
            }
        }
        AntigravityMethod::TurnsPage if !routes => {
            if let Some(turns) = value["data"].as_array_mut() {
                for turn in turns {
                    remove_field(turn, "rcInferenceRoute");
                }
            }
        }
        _ => {}
    }
}

fn project_thread(value: &mut Value, routes: bool) {
    let Some(fields) = value.as_object_mut() else {
        return;
    };
    let selected = fields.remove("rcSelectedEffort");
    if !routes && let Some(selected) = selected {
        let selected = selected
            .as_str()
            .filter(|effort| !effort.is_empty())
            .unwrap_or("high");
        fields.insert("reasoningEffort".to_owned(), json!(selected));
    }
}

fn remove_field(value: &mut Value, key: &str) {
    if let Some(fields) = value.as_object_mut() {
        fields.remove(key);
    }
}

fn decode<T: serde::de::DeserializeOwned>(params: &Value) -> Result<T, RpcError> {
    serde_json::from_value(params.clone()).map_err(|error| {
        RpcError::new(RpcCode::InvalidRequest, format!("Invalid request: {error}"))
    })
}
