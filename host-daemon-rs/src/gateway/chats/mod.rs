use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::{Arc, Mutex as StdMutex};

use anyhow::{Context, Result};
use serde::Deserialize;
use serde_json::{Value, json};

use super::transport::ClientFrame;
use super::{ClientTx, Gateway};
use crate::chats::store::{ChatStore, SaveOutcome, SaveRequest};
use crate::chats::{Chat, Harness, Member, Selection};
use crate::rpc::error::RpcCode;
use crate::rpc::{RpcError, RpcResult};

mod fork;
mod handoff;
mod history;
mod observe;
mod queue;
mod routing;
mod submit;
#[cfg(test)]
mod tests;

pub(super) use observe::ChatView;
pub(super) use routing::ChatRoute;
pub(super) use submit::SubmitRequest;

const MAX_IDLE_LOCKS: usize = 256;
const MAX_CATALOG_PAGES: usize = 8;

pub(super) struct Chats {
    pub(super) store: ChatStore,
    locks: StdMutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
    queue: queue::ChatQueue,
}

impl Chats {
    pub(super) fn new(state: Option<&Path>) -> Self {
        Self {
            store: ChatStore::new(state),
            locks: StdMutex::default(),
            queue: queue::ChatQueue::new(state),
        }
    }

    pub(super) async fn lock(&self, chat: &str) -> tokio::sync::OwnedMutexGuard<()> {
        let lock = {
            let mut locks = self.locks.lock().expect("chat locks poisoned");
            if locks.len() > MAX_IDLE_LOCKS {
                locks.retain(|_, lock| Arc::strong_count(lock) > 1);
            }
            Arc::clone(locks.entry(chat.to_owned()).or_default())
        };
        lock.lock_owned().await
    }
}

pub(super) use crate::providers::InputActivity as Activity;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct SaveParams {
    thread_id: String,
    request_id: String,
    expected_revision: u64,
    selection: Selection,
}

fn invalid(message: impl Into<String>) -> RpcError {
    RpcError::new(RpcCode::InvalidParams, message)
}

fn thread_param(params: &Value) -> Result<&str, RpcError> {
    params
        .get("threadId")
        .and_then(Value::as_str)
        .filter(|thread| crate::chats::valid_id(thread))
        .ok_or_else(|| invalid("threadId is required"))
}

fn compatibility(harness: Harness, provider: &str) -> String {
    format!("{}:{provider}", harness.as_str())
}

pub(super) fn supports_chat_route(target: &str) -> bool {
    matches!(
        target,
        "codex:openai" | "claude:claude" | "antigravity:antigravity"
    )
}

impl Gateway {
    pub(super) async fn start_chats(self: &Arc<Self>) -> Result<()> {
        self.reconcile_chat_inputs().await?;
        for (chat, member) in self.chats.store.unused_codex_members().await? {
            self.retire_unstarted(&chat, &member).await?;
        }
        self.start_chat_queue();
        Ok(())
    }

    pub(super) async fn chats_rpc(
        self: &Arc<Self>,
        client: &ClientTx,
        method: &str,
        params: Value,
    ) -> RpcResult {
        match method {
            "conversation/resolve" => {
                let chat = self.resolve_chat(thread_param(&params)?).await?;
                let mut header = self.chat_header(&chat).await?;
                if let Some(turn) = params["turnId"].as_str()
                    && let Some(selection) = self.answering_selection(&chat, turn).await?
                {
                    header["turnSelection"] = json!(selection);
                }
                Ok(header)
            }
            "conversation/input/submit" => self.submit_chat_input(client, params).await,
            "conversation/input/read" => self.read_chat_input(client, params).await,
            _ => {
                let requested = thread_param(&params)?.to_owned();
                let chat = self
                    .switched_chat(&requested)
                    .ok_or_else(|| RpcError::conversation_unresolved(&requested))?;
                self.switched_chat_rpc(&chat, &requested, method, params)
                    .await
            }
        }
    }

    pub(super) fn switched_chat(&self, thread: &str) -> Option<String> {
        self.chats.store.switched_chat(thread)
    }

    pub(super) fn public_thread(&self, thread: &str) -> String {
        self.switched_chat(thread)
            .unwrap_or_else(|| thread.to_owned())
    }

    pub(crate) fn is_switched_conversation(&self, thread: &str) -> bool {
        self.switched_chat(thread).is_some()
    }

    pub(super) async fn resolve_chat(&self, thread: &str) -> Result<String, RpcError> {
        if let Some(chat) = self.chats.store.switched_chat(thread) {
            return Ok(chat);
        }
        if self
            .chats
            .store
            .chat(thread)
            .await
            .map_err(RpcError::from)?
            .is_some()
        {
            return Ok(thread.to_owned());
        }
        self.review_header(thread)
            .await
            .map_err(|_| RpcError::conversation_unresolved(thread))?;
        Ok(thread.to_owned())
    }

    pub(super) async fn chat_members(&self, chat: &str) -> Result<Vec<Member>> {
        let members = self.chats.store.members(chat).await?;
        if !members.is_empty() {
            return Ok(members);
        }
        Ok(vec![Member {
            native: chat.to_owned(),
            chat: chat.to_owned(),
            harness: Harness::for_thread(chat),
            model_provider: None,
            state: crate::chats::MemberState::Resumable,
            coverage: 0,
        }])
    }

    pub(super) async fn member_activity(&self, member: &Member) -> Activity {
        match member.harness {
            Harness::Codex => match self.current_codex_turn(&member.native).await {
                Ok(Some(turn)) => Activity::Running(turn),
                Ok(None) if self.has_pending_codex_start(&member.native).await => Activity::Pending,
                Ok(None) => Activity::Idle,
                Err(error)
                    if member.state == crate::chats::MemberState::Minted
                        && super::control::is_unmaterialized_turns_error(
                            &member.native,
                            &error,
                        )
                        && !self.has_pending_codex_start(&member.native).await =>
                {
                    Activity::Idle
                }
                Err(_) => Activity::Pending,
            },
            Harness::Claude => {
                let Some(agent) = self.claude_agent() else {
                    return Activity::Pending;
                };
                agent.input_activity(&member.native).await
            }
            Harness::Antigravity => {
                let Some(provider) = self.antigravity() else {
                    return Activity::Pending;
                };
                match provider.interruptible_turn_id(&member.native) {
                    Some(turn) => Activity::Running(turn),
                    None if matches!(
                        provider.recovery_pending(&member.native).await,
                        Ok(false)
                    ) =>
                    {
                        Activity::Idle
                    }
                    None => Activity::Pending,
                }
            }
        }
    }

    async fn has_pending_codex_start(&self, thread: &str) -> bool {
        self.core
            .lock()
            .await
            .turns
            .pending()
            .any(|(_, pending)| pending.thread_id == thread)
    }

    async fn chat_cwd(&self, chat: &str, stored: Option<&Chat>) -> Result<String, RpcError> {
        if let Some(chat) = stored
            && !chat.cwd.trim().is_empty()
        {
            return Ok(chat.cwd.clone());
        }
        let header = self
            .review_header(chat)
            .await
            .map_err(|_| RpcError::conversation_unresolved(chat))?;
        header_cwd(&header).ok_or_else(|| RpcError::conversation_unresolved(chat))
    }

    pub(in crate::gateway) async fn conversation_directory(
        &self,
        thread: &str,
    ) -> Result<String, RpcError> {
        let chat = self
            .switched_chat(thread)
            .unwrap_or_else(|| thread.to_owned());
        let stored = self.chats.store.chat(&chat).await.map_err(RpcError::from)?;
        self.chat_cwd(&chat, stored.as_ref()).await
    }

    pub(super) async fn chat_header(&self, chat: &str) -> RpcResult {
        let stored = self.chats.store.chat(chat).await.map_err(RpcError::from)?;
        let members = self.chat_members(chat).await.map_err(RpcError::from)?;
        let origin = Harness::for_thread(chat);
        let cwd = self.chat_cwd(chat, stored.as_ref()).await?;
        let selection = self
            .effective_selection(chat, origin, stored.as_ref())
            .await?;
        let switched = stored.as_ref().is_some_and(|chat| chat.switched);
        let mut active = None;
        for member in &members {
            if let Activity::Running(turn) = self.member_activity(member).await {
                active = Some(self.active_execution(chat, member, &turn).await);
                break;
            }
        }
        let actions = chat_actions(
            !switched || self.chats.store.bound_to_origin(chat),
            stored.as_ref().is_some_and(offers_route),
        );
        let mut header = json!({
            "threadId": chat,
            "cwd": cwd,
            "revision": stored.as_ref().map_or(0, |chat| chat.revision),
            "selection": selection,
            "observationMode": observation_mode(switched, origin),
            "switched": switched,
            "actions": actions,
        });
        if let Some(hold) = self.chats.store.input_hold(chat).await? {
            header["inputHold"] = json!({"inputId":hold.input_id,"reason":hold.reason,"message":submit::HOLD_MESSAGE});
        }
        if let Some(active) = active {
            header["active"] = active;
        }
        if !switched && let Some(reason) = self.switch_disabled_reason(chat).await {
            header["actions"] = json!(
                actions
                    .into_iter()
                    .filter(|action| *action != "switch")
                    .collect::<Vec<_>>()
            );
            header["switchDisabledReason"] = json!(reason);
        }
        Ok(header)
    }

    async fn active_execution(&self, chat: &str, member: &Member, turn: &str) -> Value {
        let selection = match self.chats.store.turn_input(chat, turn).await {
            Ok(Some(record))
                if record.member.as_deref() == Some(member.native.as_str())
                    && record.selection.is_some() =>
            {
                record.selection
            }
            Ok(_) => self.native_selection(member.harness, &member.native).await,
            Err(error) => {
                tracing::warn!(%error, %chat, %turn, "the running turn's claim is unreadable");
                None
            }
        };
        let (model, effort) = selection.map_or((None, None), |selection| {
            (Some(selection.model), selection.effort)
        });
        json!({"turnId":turn,"provider":member.harness,"model":model,"effort":effort})
    }

    async fn effective_selection(
        &self,
        chat: &str,
        origin: Harness,
        stored: Option<&Chat>,
    ) -> Result<Selection, RpcError> {
        if let Some(selection) = stored.and_then(|chat| chat.selection.clone()) {
            return Ok(selection);
        }
        if let Some(selection) = self.native_selection(origin, chat).await {
            return Ok(selection);
        }
        let header = self
            .review_header(chat)
            .await
            .map_err(|_| RpcError::conversation_unresolved(chat))?;
        let text = |pointer: &str| {
            header
                .pointer(pointer)
                .and_then(Value::as_str)
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
        };
        let model = text("/thread/model")
            .or_else(|| text("/model"))
            .ok_or_else(|| {
                let mut error = RpcError::conversation_unresolved(chat);
                error.message = "the conversation's current model is unknown".into();
                error
            })?;
        Ok(Selection {
            provider: origin,
            model,
            effort: text("/thread/reasoningEffort").or_else(|| text("/reasoningEffort")),
            route: None,
            service_tier: None,
            summary: None,
        })
    }

    pub(super) async fn chat_running_turn(&self, chat: &str) -> Option<String> {
        let members = self.chat_members(chat).await.ok()?;
        let mut running = None;
        for member in &members {
            match self.member_activity(member).await {
                Activity::Running(turn) if running.is_none() => running = Some(turn),
                Activity::Idle | Activity::Background => {}
                Activity::Pending | Activity::Running(_) => return None,
            }
        }
        running
    }

    pub(super) async fn chat_tail_member(&self, chat: &str) -> Result<Option<Member>, RpcError> {
        let members = self.chat_members(chat).await.map_err(RpcError::from)?;
        let mut running = Vec::new();
        for member in &members {
            match self.member_activity(member).await {
                Activity::Running(_) => running.push(member.clone()),
                Activity::Pending => return Ok(None),
                Activity::Idle | Activity::Background => {}
            }
        }
        if running.len() > 1 {
            return Ok(None);
        }
        if let Some(member) = running.pop() {
            return Ok(Some(member));
        }
        let target = self
            .chats
            .store
            .chat(chat)
            .await
            .map_err(RpcError::from)?
            .and_then(|stored| stored.target);
        Ok(members.into_iter().find(|member| match &target {
            Some(target) => member.model_provider.as_deref() == Some(target.as_str()),
            None => member.native == chat,
        }))
    }

    pub(in crate::gateway) fn read_only_turn_root<'a>(
        &'a self,
        thread: &'a str,
    ) -> std::pin::Pin<Box<dyn Future<Output = Result<Option<std::path::PathBuf>>> + Send + 'a>>
    {
        Box::pin(async move {
            let chat = self
                .switched_chat(thread)
                .unwrap_or_else(|| thread.to_owned());
            if !self.chats.store.read_only_member(&chat, thread).await? {
                return Ok(None);
            }
            let member = self
                .chat_members(&chat)
                .await?
                .into_iter()
                .find(|member| member.native == thread)
                .ok_or_else(|| anyhow::anyhow!("the read-only conversation member is unknown"))?;
            if let Activity::Running(turn) = self.member_activity(&member).await
                && self
                    .chats
                    .store
                    .turn_input(&chat, &turn)
                    .await?
                    .is_none_or(|record| record.access.as_deref() != Some(submit::READ_ONLY))
            {
                return Ok(None);
            }
            let stored = self.chats.store.chat(&chat).await?;
            let cwd = self.chat_cwd(&chat, stored.as_ref()).await?;
            Ok(Some(cwd.into()))
        })
    }

    pub(super) async fn question_thread(&self, requested: &str) -> Result<String, String> {
        let Some(chat) = self.switched_chat(requested) else {
            return Ok(requested.to_owned());
        };
        let members = self
            .chat_members(&chat)
            .await
            .map_err(|error| format!("{error:#}"))?;
        let mut codex = members.into_iter().filter(|member| {
            member.harness == Harness::Codex && (requested == chat || member.native == requested)
        });
        match (codex.next(), codex.next()) {
            (Some(member), None) => Ok(member.native),
            (None, _) => Err("Async question state is available for Codex executions only".into()),
            (Some(_), Some(_)) => {
                Err("Questions span several Codex executions in this conversation".into())
            }
        }
    }

    pub(super) async fn switched_call_origin(
        &self,
        chat: &str,
    ) -> Result<(String, String, Option<String>, &'static str)> {
        let stored = self
            .chats
            .store
            .chat(chat)
            .await?
            .ok_or_else(|| anyhow::anyhow!("the switched conversation has no saved state"))?;
        let cwd = self.chat_cwd(chat, Some(&stored)).await?;
        let selection = stored
            .selection
            .ok_or_else(|| anyhow::anyhow!("the switched conversation has no saved selection"))?;
        Ok((
            cwd,
            selection.model,
            selection.effort,
            selection.provider.as_str(),
        ))
    }

    pub(super) async fn voice_chat_selection(
        &self,
        thread: &str,
    ) -> Option<(String, Option<String>)> {
        let chat = self.switched_chat(thread)?;
        let selection = self.chats.store.chat(&chat).await.ok()??.selection?;
        Some((selection.model, selection.effort))
    }

    async fn native_selection(&self, harness: Harness, thread: &str) -> Option<Selection> {
        let executor = match harness {
            Harness::Codex => crate::voice::session::VoiceExecutor::Native,
            Harness::Claude => crate::voice::session::VoiceExecutor::Claude,
            Harness::Antigravity => crate::voice::session::VoiceExecutor::Antigravity,
        };
        let (model, effort) = self.executor_settings(executor, thread).await.ok()??;
        Some(Selection {
            provider: harness,
            model,
            effort,
            route: None,
            service_tier: None,
            summary: None,
        })
    }

    async fn switch_disabled_reason(&self, chat: &str) -> Option<&'static str> {
        let settled = |queue: crate::providers::queued_messages::Queue| {
            queue.entries.is_empty() && queue.hold.is_none()
        };
        let empty = match Harness::for_thread(chat) {
            Harness::Codex => self
                .call_control("thread/queue/list", json!({"threadId": chat, "limit": 1}))
                .await
                .map(|page| {
                    page["data"].as_array().is_some_and(Vec::is_empty)
                        && page.get("hold").is_none_or(Value::is_null)
                }),
            Harness::Claude => match self.claude_agent() {
                Some(agent) => agent.queued_messages(chat).await.map(settled),
                None => return Some("queueUnknown"),
            },
            Harness::Antigravity => match self.antigravity() {
                Some(provider) => provider.queued_messages(chat).await.map(settled),
                None => return Some("queueUnknown"),
            },
        };
        match empty {
            Ok(true) => None,
            Ok(false) => Some("queuedMessages"),
            Err(_) => Some("queueUnknown"),
        }
    }

    pub(super) async fn save_chat_selection(&self, client: &ClientTx, params: Value) -> RpcResult {
        let keeps_route = params["selection"].get("route").is_none();
        let mut request: SaveParams =
            serde_json::from_value(params).map_err(|error| invalid(error.to_string()))?;
        if !crate::chats::valid_id(&request.request_id) {
            return Err(invalid("requestId must contain 1–512 bytes"));
        }
        request
            .selection
            .validate()
            .map_err(|error| invalid(error.to_string()))?;
        let chat = self.resolve_chat(&request.thread_id).await?;
        let mut requested = json!({
            "expectedRevision": request.expected_revision,
            "selection": request.selection,
        });
        if keeps_route && let Some(selection) = requested["selection"].as_object_mut() {
            selection.remove("route");
        }
        let fingerprint = crate::chats::fingerprint(&requested);
        if let Some(replayed) = self
            .chats
            .store
            .replayed_save(&chat, &request.request_id, &fingerprint)
            .await
            .map_err(RpcError::from)?
        {
            return self.save_reply(&chat, replayed).await;
        }
        let row = self.catalog_row(client, &request.selection).await?;
        let target = compatibility(
            request.selection.provider,
            &self.target_provider(&request.selection, &row)?,
        );
        if let Some(route) = &request.selection.route {
            self.validate_chat_route(request.selection.provider, &target, route)
                .await?;
        }
        let origin = Harness::for_thread(&chat);
        let _guard = self.chats.lock(&chat).await;
        let stored = self.chats.store.chat(&chat).await.map_err(RpcError::from)?;
        let (cwd, origin_provider) = match &stored {
            Some(stored) => {
                let members = self.chats.store.members(&chat).await?;
                let origin_provider = members
                    .iter()
                    .find(|member| member.native == chat)
                    .and_then(|member| member.model_provider.clone());
                (self.chat_cwd(&chat, Some(stored)).await?, origin_provider)
            }
            None => {
                let header = self
                    .review_header(&chat)
                    .await
                    .map_err(|_| RpcError::conversation_unresolved(&chat))?;
                (
                    header_cwd(&header).ok_or_else(|| RpcError::conversation_unresolved(&chat))?,
                    self.native_provider(origin, &chat, &header)
                        .await
                        .map(|provider| compatibility(origin, &provider)),
                )
            }
        };
        let origin_provider = origin_provider
            .ok_or_else(|| invalid("the conversation's current provider is unknown"))?;
        let current = self
            .effective_selection(&chat, origin, stored.as_ref())
            .await
            .ok();
        let already_switched = stored.as_ref().is_some_and(|chat| chat.switched);
        let switched = already_switched
            || target != origin_provider
            || current.as_ref() != Some(&request.selection);
        if switched
            && !already_switched
            && let Some(reason) = self.switch_disabled_reason(&chat).await
        {
            return Err(RpcError::new(
                RpcCode::Conflict,
                format!(
                    "switching is unavailable until the conversation's queue settles ({reason})"
                ),
            ));
        }
        if keeps_route && switched && supports_chat_route(&target) {
            let provider = request.selection.provider;
            request.selection.route = if already_switched {
                current
                    .filter(|current| current.provider == provider)
                    .and_then(|current| current.route)
            } else if provider == origin {
                self.native_route(origin, &chat).await?
            } else {
                None
            };
        }
        let outcome = self
            .chats
            .store
            .save_selection(SaveRequest {
                chat: chat.clone(),
                cwd,
                origin,
                origin_model_provider: Some(origin_provider),
                request_id: request.request_id.clone(),
                fingerprint,
                expected_revision: request.expected_revision,
                target: Some(target),
                selection: request.selection,
                switched,
            })
            .await
            .map_err(store_error)?;
        drop(_guard);
        self.save_reply(&chat, outcome).await
    }

    async fn save_reply(&self, chat: &str, outcome: SaveOutcome) -> RpcResult {
        match outcome {
            SaveOutcome::Saved(saved) => {
                let header = self.chat_header(&saved.id).await?;
                self.publish_chat_changed(&header);
                Ok(json!({"status":"saved","conversation":header}))
            }
            SaveOutcome::Replayed(_) => {
                Ok(json!({"status":"saved","conversation":self.chat_header(chat).await?}))
            }
            SaveOutcome::Superseded(_) | SaveOutcome::Conflict(_) => {
                Ok(json!({"status":"conflict","conversation":self.chat_header(chat).await?}))
            }
            SaveOutcome::RequestReused => Err(RpcError::new(
                RpcCode::Conflict,
                "requestId was already used for a different selection",
            )),
        }
    }

    pub(super) async fn save_native_settings(&self, params: Value) -> RpcResult {
        let chat = thread_param(&params)?.to_owned();
        let _guard = self.chats.lock(&chat).await;
        if let Some(owner) = self.switched_chat(&chat) {
            if params.get("model").is_none() {
                drop(_guard);
                return self.update_conversation_settings(params).await;
            }
            return Err(RpcError::upgrade_required(
                &owner,
                "conversation/settings/update",
            ));
        }
        let result = self.update_conversation_settings(params).await?;
        if self.chats.store.native_settings_changed(&chat).await? {
            let header = self.chat_header(&chat).await?;
            self.publish_chat_changed(&header);
        }
        Ok(result)
    }

    pub(super) fn publish_chat_changed(&self, header: &Value) {
        let message = json!({"method":"conversation/changed","params":header});
        match ClientFrame::encode(&message) {
            Ok(frame) => self.broadcast_claude_content(&frame, &message),
            Err(error) => tracing::warn!(%error, "failed to encode conversation change"),
        }
    }

    pub(in crate::gateway) async fn set_conversation_route(
        &self,
        thread: &str,
        route: Option<String>,
    ) -> Result<(), RpcError> {
        let Some(chat) = self.switched_chat(thread) else {
            super::conversation_routes::set(self, thread, route).await?;
            return Ok(());
        };
        let _guard = self.chats.lock(&chat).await;
        if let Some(route) = &route {
            let stored = self.chats.store.chat(&chat).await.map_err(RpcError::from)?;
            let (selection, target) = stored
                .and_then(|chat| chat.selection.zip(chat.target))
                .ok_or_else(|| RpcError::conversation_unresolved(&chat))?;
            self.validate_chat_route(selection.provider, &target, route)
                .await?;
        }
        self.chats.store.set_route(&chat, route).await?;
        Ok(())
    }

    async fn validate_chat_route(
        &self,
        provider: Harness,
        target: &str,
        route: &str,
    ) -> Result<(), RpcError> {
        if !supports_chat_route(target) {
            return Err(invalid(
                "a route can only be chosen for a model served by its harness's default provider",
            ));
        }
        if provider == Harness::Antigravity {
            return self
                .antigravity()
                .ok_or_else(|| invalid("Antigravity is unavailable"))?
                .validate_route(Some(route))
                .await;
        }
        if !self.chat_route_choices().await?[provider.as_str()]
            .as_array()
            .is_some_and(|options| options.iter().any(|id| id == route))
        {
            return Err(invalid(
                "This inference route is unavailable for the selected harness",
            ));
        }
        Ok(())
    }

    async fn native_route(
        &self,
        harness: Harness,
        thread: &str,
    ) -> Result<Option<String>, RpcError> {
        if harness == Harness::Antigravity {
            return Ok(self
                .antigravity()
                .and_then(|provider| provider.thread_route(thread)));
        }
        if !self.routes_conversations() {
            return Ok(None);
        }
        Ok(self.chat_route_choices().await?["routes"][thread]
            .as_str()
            .map(str::to_owned))
    }

    pub(crate) async fn add_switched_routes(
        &self,
        value: &mut Value,
    ) -> Result<(), super::conversation_routes::RouteError> {
        let routes = self.chats.store.routes().await.map_err(|error| {
            tracing::warn!(%error, "saved conversation routes are unreadable");
            super::conversation_routes::RouteError::new(
                503,
                "conversation_unavailable",
                "This gateway could not read its conversations",
            )
        })?;
        for (chat, route) in routes {
            value["routes"][chat] = json!(route);
        }
        Ok(())
    }

    fn routes_conversations(&self) -> bool {
        self.inference_router
            .get()
            .is_some_and(|router| router.configured())
    }

    async fn chat_route_choices(&self) -> Result<Value, RpcError> {
        use super::conversation_routes::RouteError;

        let router = self.inference_router.get().ok_or_else(|| {
            RpcError::new(RpcCode::Unavailable, "The inference router is unavailable")
        })?;
        let path = self
            .thread_routes_path()
            .await
            .map_err(|_| RouteError::installation())?;
        router
            .get(&path)
            .await
            .map_err(|error| RouteError::from_router(error).into())
    }

    async fn catalog_row(
        &self,
        client: &ClientTx,
        selection: &Selection,
    ) -> Result<Value, RpcError> {
        let mut rows = Vec::new();
        let mut cursor = Value::Null;
        for _ in 0..MAX_CATALOG_PAGES {
            let page = self
                .model_list(json!({"cursor": cursor, "includeHidden": true}))
                .await?;
            rows.extend(page["data"].as_array().cloned().unwrap_or_default());
            cursor = page["nextCursor"].clone();
            if cursor.is_null() {
                break;
            }
        }
        rows.extend(self.antigravity_model_rows(client).await);
        let row = rows
            .into_iter()
            .find(|row| {
                (row["model"] == selection.model.as_str() || row["id"] == selection.model.as_str())
                    && row["agentProvider"].as_str().unwrap_or("codex")
                        == selection.provider.as_str()
            })
            .ok_or_else(|| {
                invalid("the selected model is not in this host's catalog for that harness")
            })?;
        if let Some(effort) = &selection.effort {
            let efforts = row["supportedReasoningEfforts"].as_array();
            if efforts.is_some_and(|efforts| {
                !efforts.is_empty()
                    && !efforts
                        .iter()
                        .any(|entry| entry["reasoningEffort"] == effort.as_str())
            }) {
                return Err(invalid(
                    "the selected effort is not supported by that model",
                ));
            }
        }
        if let Some(tier) = &selection.service_tier {
            let listed = ["serviceTiers", "additionalSpeedTiers"].iter().any(|key| {
                row[key].as_array().is_some_and(|tiers| {
                    tiers.iter().any(|entry| {
                        entry == tier.as_str()
                            || entry["id"] == tier.as_str()
                            || entry["name"] == tier.as_str()
                    })
                })
            });
            let claude_fast = selection.provider == Harness::Claude && tier == "fast";
            if !listed && !claude_fast {
                return Err(invalid(
                    "the selected service tier is not offered for that model",
                ));
            }
        }
        match selection.provider {
            Harness::Claude if self.claude_agent().is_none() => {
                Err(invalid("Claude is not enabled on this host"))
            }
            Harness::Antigravity if self.antigravity().is_none() => {
                Err(invalid("Antigravity is not enabled on this host"))
            }
            _ => Ok(row),
        }
    }

    fn target_provider(&self, selection: &Selection, row: &Value) -> Result<String, RpcError> {
        Ok(match selection.provider {
            Harness::Codex => row["modelProvider"].as_str().unwrap_or("openai").to_owned(),
            Harness::Claude => self
                .claude_model_provider(&selection.model)
                .unwrap_or("claude")
                .to_owned(),
            Harness::Antigravity => "antigravity".to_owned(),
        })
    }

    async fn native_provider(
        &self,
        harness: Harness,
        thread: &str,
        header: &Value,
    ) -> Option<String> {
        match harness {
            Harness::Codex => header
                .pointer("/thread/modelProvider")
                .or_else(|| header.get("modelProvider"))
                .and_then(Value::as_str)
                .map(str::to_owned),
            Harness::Claude => {
                let model = self
                    .native_selection(harness, thread)
                    .await
                    .map(|selection| selection.model)
                    .or_else(|| {
                        header
                            .pointer("/thread/model")
                            .and_then(Value::as_str)
                            .map(str::to_owned)
                    });
                Some(
                    model
                        .as_deref()
                        .and_then(|model| self.claude_model_provider(model))
                        .unwrap_or("claude")
                        .to_owned(),
                )
            }
            Harness::Antigravity => Some("antigravity".to_owned()),
        }
    }

    pub(super) fn hidden_from_lists(&self) -> impl Fn(&str) -> bool + Send + 'static {
        let store = self.chats.store.clone();
        move |thread| store.is_secondary_member(thread)
    }

    pub(super) async fn fill_codex_chat_list(
        &self,
        params: &Value,
        result: &mut Value,
    ) -> Result<bool> {
        const ROW_MAPS: [&str; 2] = ["completionTimes", "readStates"];
        let hidden = self.hidden_from_lists();
        let visible = |row: &Value| row["id"].as_str().is_none_or(|id| !hidden(id));
        let Some(rows) = result.get_mut("data").and_then(Value::as_array_mut) else {
            return Ok(false);
        };
        let requested = rows.len();
        rows.retain(visible);
        if rows.len() == requested {
            return Ok(false);
        }
        let mut rows = std::mem::take(rows);
        let mut cursor = result["nextCursor"].take();
        while rows.len() < requested
            && let Some(after) = cursor.as_str()
        {
            let mut params = params.as_object().cloned().unwrap_or_default();
            params.insert("cursor".into(), json!(after));
            params.insert("limit".into(), json!(requested - rows.len()));
            let mut page = self
                .call_control("thread/list", Value::Object(params))
                .await?;
            let more = page
                .get_mut("data")
                .and_then(Value::as_array_mut)
                .map(std::mem::take)
                .context("Codex thread list page has no data")?;
            cursor = page["nextCursor"].take();
            if more.is_empty() {
                break;
            }
            rows.extend(more.into_iter().filter(visible));
            for key in ROW_MAPS {
                if let (Some(known), Some(added)) = (
                    result.get_mut(key).and_then(Value::as_object_mut),
                    page.get_mut(key).and_then(Value::as_object_mut),
                ) {
                    known.append(added);
                }
            }
        }
        for key in ROW_MAPS {
            if let Some(known) = result.get_mut(key).and_then(Value::as_object_mut) {
                known.retain(|id, _| !hidden(id));
            }
        }
        result["data"] = Value::Array(rows);
        result["nextCursor"] = cursor;
        Ok(true)
    }

    pub(super) async fn project_chat_list(&self, result: &mut Value) -> bool {
        let Some(rows) = result.get_mut("data").and_then(Value::as_array_mut) else {
            return false;
        };
        let mut changed = false;
        for row in rows.iter_mut() {
            let Some(id) = row["id"].as_str().map(str::to_owned) else {
                continue;
            };
            if self.chats.store.switched_chat(&id).as_deref() == Some(id.as_str())
                && let Ok(Some(mut chat)) = self.chats.store.chat(&id).await
            {
                if chat.cwd.trim().is_empty() {
                    let Some(cwd) = header_cwd(row) else { continue };
                    chat.cwd = cwd;
                }
                row["rcConversation"] = stored_header(
                    &chat,
                    Harness::for_thread(&id),
                    self.chats.store.bound_to_origin(&id),
                );
                if let Some(selection) = &chat.selection {
                    row["model"] = json!(selection.model);
                }
                self.name_public_source(row);
                changed = true;
            }
        }
        changed
    }

    fn name_public_source(&self, thread: &mut Value) {
        if let Some(source) = thread["forkedFromId"]
            .as_str()
            .and_then(|source| self.switched_chat(source))
        {
            thread["forkedFromId"] = json!(source);
        }
    }

    pub(super) fn project_active_turns(&self, turns: &mut Value) {
        let Some(rows) = turns.as_array_mut() else {
            return;
        };
        for row in rows.iter_mut() {
            if let Some(chat) = row["threadId"]
                .as_str()
                .and_then(|thread| self.chats.store.switched_chat(thread))
            {
                row["threadId"] = json!(chat);
            }
        }
        let mut seen = HashSet::new();
        rows.retain(|row| {
            row["threadId"].as_str().is_none_or(|thread| {
                self.chats.store.switched_chat(thread).is_none()
                    || seen.insert((thread.to_owned(), row["turnId"].clone().to_string()))
            })
        });
    }
}

fn offers_route(chat: &Chat) -> bool {
    chat.switched && chat.target.as_deref().is_some_and(supports_chat_route)
}

fn chat_actions(native_operations: bool, route: bool) -> Vec<&'static str> {
    let mut actions = vec![
        "switch",
        "start",
        "steer",
        "interrupt",
        "queue",
        "voice",
        "rename",
        "fork",
        "changes",
    ];
    if native_operations {
        actions.push("compact");
    }
    if route {
        actions.push("route");
    }
    actions
}

fn observation_mode(switched: bool, origin: Harness) -> &'static str {
    if switched || origin != Harness::Codex {
        "gateway"
    } else {
        "native"
    }
}

fn stored_header(chat: &Chat, origin: Harness, native_operations: bool) -> Value {
    json!({
        "threadId": chat.id,
        "cwd": chat.cwd,
        "revision": chat.revision,
        "selection": chat.selection,
        "observationMode": observation_mode(chat.switched, origin),
        "switched": chat.switched,
        "actions": chat_actions(!chat.switched || native_operations, offers_route(chat)),
    })
}

fn header_cwd(header: &Value) -> Option<String> {
    header
        .pointer("/thread/cwd")
        .or_else(|| header.get("cwd"))
        .and_then(Value::as_str)
        .filter(|cwd| !cwd.trim().is_empty())
        .map(str::to_owned)
}

pub(super) fn store_error(error: anyhow::Error) -> RpcError {
    if let Some(capacity) = error.downcast_ref::<crate::chats::store::StoreCapacity>() {
        return RpcError::new(
            RpcCode::Capacity,
            format!("too many {capacity}; retry after earlier work settles"),
        )
        .with_data(crate::rpc::error::RpcData::ResourceCapacity {
            resource: capacity.0,
        });
    }
    RpcError::from(error)
}

pub(super) fn missing_turn(chat: &str, turn: &str) -> RpcError {
    RpcError::turn_not_running(
        "This turn is not part of the conversation",
        chat,
        Some(turn),
    )
}

pub(super) fn single<T>(mut values: Vec<T>, chat: &str, turn: &str) -> Result<Option<T>, RpcError> {
    match values.len() {
        0 => Ok(None),
        1 => Ok(values.pop()),
        _ => Err(RpcError::new(
            RpcCode::Conflict,
            format!("turn {turn} is ambiguous in conversation {chat}; address the exact execution"),
        )),
    }
}
