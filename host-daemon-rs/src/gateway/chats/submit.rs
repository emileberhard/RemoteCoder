use std::sync::Arc;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use tokio::sync::oneshot;

use super::handoff::{Delivery, Handoff};
use super::{Activity, invalid, store_error, thread_param};
use crate::auth::installation_credentials::Grant;
use crate::chats::store::{ClaimOutcome, EVIDENCE_UNAVAILABLE, INACTIVE_UNKNOWN};
use crate::chats::{
    Chat, Coverage, Disposition, Harness, IfActive, InputMode, InputRecord, Member, MemberState,
    Selection,
};
use crate::gateway::{ClientTx, Gateway};
use crate::rpc::error::RpcCode;
use crate::rpc::{RpcError, RpcResult};

pub(super) const BACKGROUND_WORK: &str = "backgroundWork";
const FULL_ACCESS: &str = "full-access";
pub(super) const READ_ONLY: &str = "read-only";
const EVIDENCE_PAGE: u32 = 100;
const EVIDENCE_PAGES: usize = 8;
const RECONCILE_DELAYS: [u64; 4] = [5, 10, 20, 40];
pub(super) const HOLD_MESSAGE: &str =
    "An earlier message may have been sent. This chat is waiting for delivery confirmation.";
const STEER_CONTEXT: &str = "remote_coder_steer_context";
const VOICE_CONTEXT: &str = "remote_coder_voice";

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(in crate::gateway) struct LegacySelection {
    provider: Harness,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    effort: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(in crate::gateway) struct Constraints {
    access: String,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    account: Option<String>,
    #[serde(default)]
    legacy_selection: Option<LegacySelection>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(in crate::gateway) struct Automation {
    id: String,
    run_id: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(in crate::gateway) struct SubmitRequest {
    pub(in crate::gateway) thread_id: String,
    pub(in crate::gateway) input_id: String,
    pub(in crate::gateway) input: Value,
    pub(in crate::gateway) if_active: IfActive,
    #[serde(default)]
    pub(in crate::gateway) expected_revision: Option<u64>,
    #[serde(default)]
    pub(in crate::gateway) expected_turn_id: Option<String>,
    #[serde(default)]
    pub(in crate::gateway) constraints: Option<Constraints>,
    #[serde(default)]
    pub(in crate::gateway) automation: Option<Automation>,
    #[serde(default)]
    pub(in crate::gateway) retry_attempt: Option<u32>,
    #[serde(default)]
    pub(in crate::gateway) additional_context: Option<Map<String, Value>>,
    #[serde(default)]
    pub(in crate::gateway) cyber_access_program: Option<Value>,
    #[serde(default)]
    pub(in crate::gateway) collaboration_mode: Option<Value>,
    #[serde(skip)]
    pub(in crate::gateway) voice: bool,
}

impl SubmitRequest {
    pub(in crate::gateway) fn new(
        thread_id: &str,
        input_id: &str,
        input: Value,
        if_active: IfActive,
    ) -> Self {
        Self {
            thread_id: thread_id.to_owned(),
            input_id: input_id.to_owned(),
            input,
            if_active,
            expected_revision: None,
            expected_turn_id: None,
            constraints: None,
            automation: None,
            retry_attempt: None,
            additional_context: None,
            cyber_access_program: None,
            collaboration_mode: None,
            voice: false,
        }
    }

    fn fingerprint(&self) -> String {
        crate::chats::fingerprint(&json!({
            "inputId": self.input_id,
            "input": self.input,
            "ifActive": self.if_active,
            "expectedTurnId": self.expected_turn_id,
            "constraints": self.constraints,
            "automation": self.automation,
            "additionalContext": self.additional_context,
            "cyberAccessProgram": self.cyber_access_program,
            "collaborationMode": self.collaboration_mode,
        }))
    }

    fn validate(&self) -> Result<(), RpcError> {
        if !crate::chats::valid_id(&self.input_id) {
            return Err(invalid(
                "inputId must contain 1–512 bytes without control characters",
            ));
        }
        if !self.input.as_array().is_some_and(|input| !input.is_empty()) {
            return Err(invalid(
                "input must be a nonempty array of turn input items",
            ));
        }
        if self
            .expected_turn_id
            .as_deref()
            .is_some_and(|turn| !crate::chats::valid_id(turn))
        {
            return Err(invalid("expectedTurnId is invalid"));
        }
        if self.expected_turn_id.is_some() && self.if_active != IfActive::Steer {
            return Err(invalid("expectedTurnId requires ifActive steer"));
        }
        if self.retry_attempt == Some(0) {
            return Err(invalid(
                "retryAttempt names the previous attempt, starting at 1",
            ));
        }
        if let Some(constraints) = &self.constraints {
            if !matches!(constraints.access.as_str(), FULL_ACCESS | READ_ONLY) {
                return Err(invalid(
                    "constraints.access must be full-access or read-only",
                ));
            }
            if constraints
                .account
                .as_deref()
                .is_some_and(|account| !crate::providers::claude::valid_id(account))
            {
                return Err(invalid("constraints.account is invalid"));
            }
        }
        if let Some(automation) = &self.automation
            && (!crate::chats::valid_id(&automation.id)
                || !crate::chats::valid_id(&automation.run_id))
        {
            return Err(invalid("automation id and runId are required"));
        }
        Ok(())
    }

    fn read_only(&self) -> bool {
        self.constraints
            .as_ref()
            .is_some_and(|constraints| constraints.access == READ_ONLY)
    }

    fn account(&self) -> Option<&str> {
        self.constraints
            .as_ref()
            .and_then(|constraints| constraints.account.as_deref())
    }

    fn legacy(&self) -> Option<&LegacySelection> {
        self.constraints
            .as_ref()
            .and_then(|constraints| constraints.legacy_selection.as_ref())
    }

    fn codex_context(&self) -> Map<String, Value> {
        let mut context = self.additional_context.clone().unwrap_or_default();
        if self.voice {
            context.insert(
                VOICE_CONTEXT.into(),
                json!({"kind":"application","value":crate::providers::session_context::VOICE_CALL_AGENT_CONTEXT}),
            );
        }
        context
    }

    fn context_note(&self, extra: Option<String>) -> Option<String> {
        let mut notes: Vec<String> = self
            .additional_context
            .iter()
            .flat_map(|context| context.values())
            .filter_map(|entry| entry["value"].as_str().map(str::to_owned))
            .collect();
        notes.extend(extra);
        (!notes.is_empty()).then(|| notes.join("\n\n"))
    }
}

pub(in crate::gateway) fn producer(grant: &Grant) -> String {
    match grant {
        Grant::Operator => "operator".to_owned(),
        Grant::Installation { id, .. } => format!("installation:{id}"),
        Grant::Peer { host, .. } => format!("peer:{host}"),
    }
}

fn delivery_message(disposition: Disposition, reason: &str) -> &'static str {
    match reason.split_once(':').map_or(reason, |(code, _)| code) {
        EVIDENCE_UNAVAILABLE if disposition == Disposition::Unknown => {
            "Delivery is unconfirmed. Later messages are on hold."
        }
        EVIDENCE_UNAVAILABLE => HOLD_MESSAGE,
        INACTIVE_UNKNOWN => "The chat stopped before confirming this message.",
        "retryUnconfirmed" => {
            "The previous attempt couldn’t be verified. The gateway hasn’t retried it."
        }
        BACKGROUND_WORK => "Wait for Claude’s background work to finish before switching.",
        "busy" => "The chat was busy, so this message wasn’t sent.",
        "revisionChanged" => {
            "The model changed on another device. Check the selection before sending again."
        }
        "inputChanged" => "This message ID was already used for a different message.",
        "turnChanged" | "turnNotRunning" => "The original turn is no longer running.",
        "activityAmbiguous" => "More than one turn is running. Wait for them to finish.",
        "legacySelectionIncompatible" => "This automation’s model no longer matches the chat.",
        "accessIncompatible" | "accessUnavailable" => {
            "The selected model can’t use the required access."
        }
        "cwdMismatch" => "This chat uses a different working directory.",
        "accountIncompatible" => "This chat can’t use the requested account.",
        "unsupportedForHarness" | "unsupportedForSteer" => {
            "The current model can’t accept this input."
        }
        "routeUnavailable" => "The selected inference route is unavailable.",
        "handoffUnavailable" => "The earlier messages are unavailable for this switch.",
        "handoffNotDelivered" => "The earlier messages didn’t reach the new model.",
        "gatewayRestartedBeforeSend" | "gatewayDraining" => {
            "The gateway restarted before sending this message."
        }
        _ if disposition == Disposition::Unknown => "Delivery is unconfirmed.",
        _ => "The gateway didn’t send this message.",
    }
}

fn reply(record: &InputRecord) -> Value {
    let mut reply = json!({
        "threadId": record.chat,
        "inputId": record.input_id,
        "disposition": record.disposition,
        "attempt": record.attempt,
    });
    for (key, value) in [
        ("revision", record.revision.map(Value::from)),
        ("turnId", record.turn_id.clone().map(Value::from)),
        ("provider", record.provider.map(|provider| json!(provider))),
        ("mode", record.mode.map(|mode| json!(mode))),
        ("reason", record.reason.clone().map(Value::from)),
    ] {
        if let Some(value) = value {
            reply[key] = value;
        }
    }
    if let Some(reason) = &record.reason {
        reply["message"] = json!(delivery_message(record.disposition, reason));
    }
    if record.disposition == Disposition::NotStarted && record.retryable {
        reply["retryable"] = json!(true);
    }
    reply
}

pub(super) enum Retry {
    TransientOnly,
    StartNow,
}

pub(in crate::gateway) struct Submission {
    pub(in crate::gateway) reply: Value,
    outcome: Option<oneshot::Receiver<Value>>,
}

impl Submission {
    fn done(reply: Value) -> Self {
        Self {
            reply,
            outcome: None,
        }
    }

    pub(in crate::gateway) async fn settled(self) -> Value {
        match self.outcome {
            Some(outcome) => outcome.await.unwrap_or(self.reply),
            None => self.reply,
        }
    }
}

struct Refusal(&'static str, String);

impl Refusal {
    fn reason(&self) -> String {
        if self.1.is_empty() {
            self.0.to_owned()
        } else {
            format!("{}: {}", self.0, self.1)
        }
    }
}

pub(super) struct Target {
    pub(super) harness: Harness,
    origin: Harness,
    compat: Option<String>,
    pub(super) selection: Option<Selection>,
    legacy: bool,
    pub(super) member: Option<Member>,
    applies_route: bool,
}

enum Work {
    Steer { member: Member, turn: String },
    Start(Box<StartWork>),
}

struct StartWork {
    stored: Option<Chat>,
    cwd: String,
    target: Target,
}

struct CodexAccess {
    policy: Option<Value>,
    restores: bool,
}

enum Sent {
    Accepted(String),
    NotStarted { reason: String, retryable: bool },
    Unknown(String),
}

impl Sent {
    fn steer_result(self, producer: &str, request: &SubmitRequest) -> Self {
        match self {
            Sent::NotStarted { reason, .. }
                if reason == "turnNotRunning"
                    && request.expected_turn_id.is_none()
                    && producer == crate::gateway::agent_waits::PRODUCER =>
            {
                Sent::not_started(reason, true)
            }
            other => other,
        }
    }

    fn not_started(reason: impl Into<String>, retryable: bool) -> Self {
        Self::NotStarted {
            reason: reason.into(),
            retryable,
        }
    }
}

impl Gateway {
    pub(in crate::gateway) async fn submit_chat_input(
        self: &Arc<Self>,
        client: &ClientTx,
        params: Value,
    ) -> RpcResult {
        let request: SubmitRequest =
            serde_json::from_value(params).map_err(|error| invalid(error.to_string()))?;
        request.validate()?;
        if request
            .input_id
            .starts_with(crate::agents::jobs::store::waits::PREFIX)
        {
            return Err(invalid("command wait IDs are reserved for the runtime"));
        }
        if request.automation.is_some() && !matches!(client.grant, Grant::Operator) {
            return Err(invalid(
                "automation attribution requires the operator credential",
            ));
        }
        let chat = self.resolve_chat(&request.thread_id).await?;
        Ok(self
            .submit_input(&chat, &producer(&client.grant), request)
            .await?
            .reply)
    }

    pub(in crate::gateway) async fn read_chat_input(
        &self,
        client: &ClientTx,
        params: Value,
    ) -> RpcResult {
        let thread = thread_param(&params)?;
        let input = params["inputId"]
            .as_str()
            .filter(|input| crate::chats::valid_id(input))
            .ok_or_else(|| invalid("inputId is required"))?;
        let chat = self.resolve_chat(thread).await?;
        let producer = producer(&client.grant);
        if let Some(hold) = self.chats.store.input_hold(&chat).await?
            && hold.producer == producer
            && hold.input_id == input
        {
            let _guard = self.chats.lock(&chat).await;
            self.recheck_hold(&chat).await?;
        }
        Ok(
            match self
                .chats
                .store
                .input(&chat, &producer, input)
                .await
                .map_err(RpcError::from)?
            {
                Some(record) => reply(&record),
                None => json!({"threadId":chat,"inputId":input,"disposition":Disposition::Missing}),
            },
        )
    }

    pub(in crate::gateway) async fn submit_input(
        self: &Arc<Self>,
        chat: &str,
        producer: &str,
        request: SubmitRequest,
    ) -> Result<Submission, RpcError> {
        let guard = self.chats.lock(chat).await;
        self.submit_locked(chat, producer, request, guard, Retry::TransientOnly)
            .await
    }

    pub(super) async fn submit_locked(
        self: &Arc<Self>,
        chat: &str,
        producer: &str,
        request: SubmitRequest,
        guard: tokio::sync::OwnedMutexGuard<()>,
        retry: Retry,
    ) -> Result<Submission, RpcError> {
        let held = self.recheck_hold(chat).await?;
        let fingerprint = request.fingerprint();
        let mut attempt = 1;
        if let Some(existing) = self
            .chats
            .store
            .input(chat, producer, &request.input_id)
            .await
            .map_err(RpcError::from)?
        {
            if existing.fingerprint != fingerprint {
                return Ok(Submission::done(transient(
                    chat,
                    &request,
                    Disposition::Conflict,
                    "inputChanged",
                )));
            }
            match request.retry_attempt {
                Some(previous)
                    if existing.disposition == Disposition::NotStarted
                        && (existing.retryable || matches!(retry, Retry::StartNow))
                        && previous == existing.attempt =>
                {
                    attempt = previous + 1;
                }
                _ => return Ok(Submission::done(reply(&existing))),
            }
        } else if request.retry_attempt.is_some() {
            return Ok(Submission::done(transient(
                chat,
                &request,
                Disposition::Missing,
                "retryUnconfirmed",
            )));
        }
        let stored = self.chats.store.chat(chat).await.map_err(RpcError::from)?;
        let revision = stored.as_ref().map_or(0, |chat| chat.revision);
        if request
            .expected_revision
            .is_some_and(|expected| expected != revision)
        {
            let mut conflict = transient(chat, &request, Disposition::Conflict, "revisionChanged");
            conflict["revision"] = json!(revision);
            return Ok(Submission::done(conflict));
        }
        if held {
            return Ok(Submission::done(transient(
                chat,
                &request,
                Disposition::Wait,
                EVIDENCE_UNAVAILABLE,
            )));
        }
        let cwd = self.chat_cwd(chat, stored.as_ref()).await?;
        let members = self.chat_members(chat).await.map_err(RpcError::from)?;
        let origin = members
            .iter()
            .find(|member| member.native == chat)
            .cloned()
            .ok_or_else(|| RpcError::conversation_unresolved(chat))?;
        let retargeted = stored.as_ref().is_some_and(|chat| {
            chat.switched && chat.target.as_deref() != origin.model_provider.as_deref()
        });
        let mut record = InputRecord {
            chat: chat.to_owned(),
            producer: producer.to_owned(),
            input_id: request.input_id.clone(),
            fingerprint,
            disposition: Disposition::Claimed,
            attempt,
            revision: Some(revision),
            member: None,
            provider: None,
            mode: Some(InputMode::Start),
            turn_id: None,
            reason: None,
            coverage: None,
            retryable: false,
            access: request
                .constraints
                .as_ref()
                .map(|constraints| constraints.access.clone()),
            account: request.account().map(str::to_owned),
            selection: None,
        };
        if let Some(legacy) = request.legacy()
            && (retargeted || legacy.provider != origin.harness)
        {
            let refusal = Refusal(
                "legacySelectionIncompatible",
                "the conversation no longer runs the rule's original harness".into(),
            );
            return self
                .finish(record, Disposition::Blocked, refusal.reason())
                .await;
        }
        let mut running = Vec::new();
        let mut pending = false;
        let mut background = Vec::new();
        for member in &members {
            match self.member_activity(member).await {
                Activity::Running(turn) => running.push((member.clone(), turn)),
                Activity::Pending => pending = true,
                Activity::Background => background.push(member),
                Activity::Idle => {}
            }
        }
        let holds = self
            .chats
            .store
            .holds_order(chat, Some((producer, &request.input_id)))
            .await
            .map_err(RpcError::from)?;
        if !running.is_empty() || pending || holds {
            return match request.if_active {
                IfActive::Queue => Ok(Submission::done(transient(
                    chat,
                    &request,
                    Disposition::Wait,
                    "busy",
                ))),
                IfActive::Skip => {
                    self.finish(record, Disposition::Skipped, "busy".into())
                        .await
                }
                IfActive::Steer if pending || holds => Ok(Submission::done(transient(
                    chat,
                    &request,
                    Disposition::Wait,
                    "busy",
                ))),
                IfActive::Steer if running.len() > 1 => Ok(Submission::done(transient(
                    chat,
                    &request,
                    Disposition::Conflict,
                    "activityAmbiguous",
                ))),
                IfActive::Steer => {
                    let (member, turn) = running.remove(0);
                    if request
                        .expected_turn_id
                        .as_deref()
                        .is_some_and(|expected| expected != turn)
                    {
                        return Ok(Submission::done(transient(
                            chat,
                            &request,
                            Disposition::Conflict,
                            "turnChanged",
                        )));
                    }
                    if let Err(refusal) =
                        self.check_steer(chat, &request, &member, &turn, &cwd).await
                    {
                        return self
                            .finish(record, Disposition::Blocked, refusal.reason())
                            .await;
                    }
                    record.mode = Some(InputMode::Steer);
                    record.provider = Some(member.harness);
                    record.member = Some(member.native.clone());
                    record.turn_id = Some(turn.clone());
                    let record = match self.chats.store.claim(record).await.map_err(store_error)? {
                        ClaimOutcome::Claimed(record) => record,
                        ClaimOutcome::Existing(existing) => {
                            return Ok(Submission::done(reply(&existing)));
                        }
                    };
                    drop(guard);
                    Ok(self
                        .continue_claim(record, Work::Steer { member, turn }, request)
                        .await)
                }
            };
        }
        if let Some(expected) = &request.expected_turn_id {
            record.mode = Some(InputMode::Steer);
            record.turn_id = Some(expected.clone());
            return self
                .finish(record, Disposition::Skipped, "turnNotRunning".into())
                .await;
        }
        let target = match self
            .plan_target(chat, stored.as_ref(), &members, &origin, &request)
            .await
        {
            Ok(target) => target,
            Err(refusal) => {
                return self
                    .finish(record, Disposition::Blocked, refusal.reason())
                    .await;
            }
        };
        if background
            .iter()
            .any(|member| Some(*member) != target.member.as_ref())
        {
            return match request.if_active {
                IfActive::Skip => {
                    self.finish(record, Disposition::Skipped, BACKGROUND_WORK.into())
                        .await
                }
                IfActive::Queue | IfActive::Steer => Ok(Submission::done(transient(
                    chat,
                    &request,
                    Disposition::Wait,
                    BACKGROUND_WORK,
                ))),
            };
        }
        record.provider = Some(target.harness);
        record.selection = target.selection.clone();
        if let Err(refusal) = check_start(&request, target.harness, &cwd) {
            return self
                .finish(record, Disposition::Blocked, refusal.reason())
                .await;
        }
        record.member = target.member.as_ref().map(|member| member.native.clone());
        let record = match self.chats.store.claim(record).await.map_err(store_error)? {
            ClaimOutcome::Claimed(record) => record,
            ClaimOutcome::Existing(existing) => return Ok(Submission::done(reply(&existing))),
        };
        drop(guard);
        Ok(self
            .continue_claim(
                record,
                Work::Start(Box::new(StartWork {
                    stored,
                    cwd,
                    target,
                })),
                request,
            )
            .await)
    }

    async fn continue_claim(
        self: &Arc<Self>,
        record: InputRecord,
        work: Work,
        request: SubmitRequest,
    ) -> Submission {
        let claimed = reply(&record);
        let fallback = record.clone();
        let (sender, outcome) = oneshot::channel();
        let gateway = Arc::clone(self);
        let spawned = self.command_tasks.spawn("chat input", async move {
            let chat = record.chat.clone();
            let settled = match work {
                Work::Steer { member, turn } => {
                    gateway.steer_claim(record, &member, &turn, &request).await
                }
                Work::Start(work) => {
                    let StartWork {
                        stored,
                        cwd,
                        target,
                    } = *work;
                    gateway
                        .start_claim(record, stored, cwd, target, &request)
                        .await
                }
            };
            if settled["reason"] != BACKGROUND_WORK {
                gateway.request_chat_drain(&chat);
            }
            let _ = sender.send(settled);
            Ok(())
        });
        if spawned {
            return Submission {
                reply: claimed,
                outcome: Some(outcome),
            };
        }
        Submission::done(
            self.settle(
                fallback,
                Disposition::NotStarted,
                Some("gatewayDraining".into()),
                None,
                true,
            )
            .await,
        )
    }

    async fn finish(
        &self,
        mut record: InputRecord,
        disposition: Disposition,
        reason: String,
    ) -> Result<Submission, RpcError> {
        record.disposition = disposition;
        record.reason = Some(reason);
        match self
            .chats
            .store
            .claim(record.clone())
            .await
            .map_err(store_error)?
        {
            ClaimOutcome::Claimed(_) => {}
            ClaimOutcome::Existing(existing) => return Ok(Submission::done(reply(&existing))),
        }
        Ok(Submission::done(reply(&record)))
    }

    async fn check_steer(
        &self,
        chat: &str,
        request: &SubmitRequest,
        member: &Member,
        turn: &str,
        cwd: &str,
    ) -> Result<(), Refusal> {
        check_common(request, member.harness, cwd)?;
        if request.cyber_access_program.is_some() || request.collaboration_mode.is_some() {
            return Err(Refusal(
                "unsupportedForSteer",
                "cyberAccessProgram and collaborationMode apply only when a turn starts".into(),
            ));
        }
        if !request.read_only() && request.account().is_none() {
            return Ok(());
        }
        let started = self
            .chats
            .store
            .turn_input(chat, turn)
            .await
            .map_err(|error| Refusal("accessIncompatible", format!("{error:#}")))?;
        if request.read_only()
            && (member.harness != Harness::Codex
                || started
                    .as_ref()
                    .is_none_or(|record| record.access.as_deref() != Some(READ_ONLY)))
        {
            return Err(Refusal(
                "accessIncompatible",
                "the running turn is not proven to run read-only".into(),
            ));
        }
        if let Some(account) = request.account()
            && (member.harness != Harness::Claude
                || started
                    .as_ref()
                    .is_none_or(|record| record.account.as_deref() != Some(account)))
        {
            return Err(Refusal(
                "accountIncompatible",
                "the running turn is not proven to use that Claude account".into(),
            ));
        }
        Ok(())
    }

    async fn plan_target(
        &self,
        chat: &str,
        stored: Option<&Chat>,
        members: &[Member],
        origin: &Member,
        request: &SubmitRequest,
    ) -> Result<Target, Refusal> {
        let switched = stored.is_some_and(|chat| chat.switched);
        if let Some(legacy) = request.legacy().cloned() {
            if let Some(model) = &legacy.model
                && !self.catalog_knows(legacy.provider, model).await
            {
                return Err(Refusal(
                    "legacySelectionIncompatible",
                    format!("{model} is not in this host's catalog"),
                ));
            }
            let base = match stored.and_then(|chat| chat.selection.clone()) {
                Some(selection) => Some(selection),
                None => self.native_selection(origin.harness, chat).await,
            };
            let selection = match (legacy.model, base) {
                (Some(model), base) => Some(Selection {
                    provider: legacy.provider,
                    model,
                    effort: legacy.effort.or(base.and_then(|base| base.effort)),
                    route: None,
                    service_tier: None,
                    summary: None,
                }),
                (None, Some(base)) => Some(Selection {
                    effort: legacy.effort.or(base.effort.clone()),
                    ..base
                }),
                (None, None) => None,
            };
            return Ok(Target {
                harness: origin.harness,
                compat: origin.model_provider.clone(),
                selection,
                legacy: true,
                origin: origin.harness,
                member: Some(origin.clone()),
                applies_route: false,
            });
        }
        let Some(selection) = stored.and_then(|chat| chat.selection.clone()) else {
            return Ok(Target {
                harness: origin.harness,
                compat: origin.model_provider.clone(),
                selection: None,
                legacy: false,
                origin: origin.harness,
                member: Some(origin.clone()),
                applies_route: false,
            });
        };
        let compat = stored.and_then(|chat| chat.target.clone());
        let member = match &compat {
            Some(compat) => members
                .iter()
                .find(|member| member.model_provider.as_deref() == Some(compat.as_str()))
                .cloned(),
            None => Some(origin.clone()),
        };
        if member.is_none() && !switched {
            return Err(Refusal(
                "conversationUnresolved",
                "the selected harness has no execution in this conversation".into(),
            ));
        }
        Ok(Target {
            harness: selection.provider,
            applies_route: compat.as_deref().is_some_and(super::supports_chat_route),
            compat,
            selection: Some(selection),
            legacy: false,
            origin: origin.harness,
            member,
        })
    }

    async fn steer_claim(
        self: &Arc<Self>,
        mut record: InputRecord,
        member: &Member,
        turn: &str,
        request: &SubmitRequest,
    ) -> Value {
        if self.is_draining() {
            return self
                .settle(
                    record,
                    Disposition::NotStarted,
                    Some("gatewayDraining".into()),
                    None,
                    true,
                )
                .await;
        }
        if let Err(error) = self.attribute_wait(&record, &member.native, request).await {
            return self
                .settle(
                    record,
                    Disposition::NotStarted,
                    Some(error.to_string()),
                    None,
                    true,
                )
                .await;
        }
        record.disposition = Disposition::Sending;
        if let Err(error) = self.chats.store.update_input(&record).await {
            tracing::warn!(%error, chat = %record.chat, "chat steer could not record its send attempt");
            record.disposition = Disposition::Claimed;
            return reply(&record);
        }
        let mut params = json!({
            "threadId": member.native,
            "expectedTurnId": turn,
            "input": request.input,
            "clientUserMessageId": record.native_client_id(),
        });
        let sent = match member.harness {
            Harness::Codex => {
                let context = request.codex_context();
                if !context.is_empty() {
                    params["additionalContext"] = Value::Object(context);
                }
                match self.call_control("turn/steer", params).await {
                    Ok(response) if response["turnId"] == turn => Sent::Accepted(turn.to_owned()),
                    Ok(_) => Sent::Unknown("Codex returned a receipt for another turn".into()),
                    Err(error) => codex_failure(&error),
                }
            }
            Harness::Claude => {
                if let Some(note) = request.context_note(None) {
                    params["additionalContext"] =
                        json!({(STEER_CONTEXT): {"kind":"application","value":note}});
                }
                match self.claude_turn_steer(&params).await {
                    Ok(_) => Sent::Accepted(turn.to_owned()),
                    Err(error) => provider_failure(&error),
                }
            }
            Harness::Antigravity => {
                if let Some(context) = &request.additional_context {
                    params["additionalContext"] = Value::Object(context.clone());
                }
                match self.antigravity() {
                    Some(provider) => {
                        match crate::providers::antigravity::TurnRequest::from_params(&params) {
                            Ok(input) => match provider.steer(turn, input).await {
                                Ok(_) => Sent::Accepted(turn.to_owned()),
                                Err(error) => provider_failure(&error),
                            },
                            Err(error) => {
                                Sent::not_started(format!("invalidInput: {}", error.message), false)
                            }
                        }
                    }
                    None => Sent::not_started("providerUnavailable", false),
                }
            }
        };
        let sent = sent.steer_result(&record.producer, request);
        self.settle_sent(record, sent).await
    }

    async fn start_claim(
        self: &Arc<Self>,
        mut record: InputRecord,
        stored: Option<Chat>,
        cwd: String,
        target: Target,
        request: &SubmitRequest,
    ) -> Value {
        let chat = record.chat.clone();
        let switched = stored.as_ref().is_some_and(|chat| chat.switched);
        let handoff = if switched && let Some(stored) = &stored {
            match self.gather_handoff(stored, &target).await {
                Ok(handoff) => handoff,
                Err(error) => {
                    return self
                        .settle(
                            record,
                            Disposition::Blocked,
                            Some(format!("handoffUnavailable: {error:#}")),
                            None,
                            false,
                        )
                        .await;
                }
            }
        } else {
            None
        };
        let generation = self.control.current();
        let (member, policy) = match &target.member {
            Some(member) => (member.clone(), None),
            None => match self.create_member(&chat, &cwd, &target, request).await {
                Ok(created) => created,
                Err(reason) => {
                    return self
                        .settle(record, Disposition::NotStarted, Some(reason), None, true)
                        .await;
                }
            },
        };
        record.member = Some(member.native.clone());
        if target.applies_route
            && let Some(selection) = &target.selection
            && let Err(reason) = self
                .apply_chat_route(&member, selection.route.clone())
                .await
        {
            return self
                .settle(record, Disposition::NotStarted, Some(reason), None, true)
                .await;
        }
        if member.harness == Harness::Codex
            && member.state == MemberState::Resumable
            && let Err(error) = self
                .call_control(
                    "thread/resume",
                    json!({"threadId": member.native, "excludeTurns": true}),
                )
                .await
        {
            return self
                .settle(
                    record,
                    Disposition::NotStarted,
                    Some(format!("memberUnavailable: {error:#}")),
                    None,
                    true,
                )
                .await;
        }
        if switched
            && member.harness == Harness::Codex
            && let Some(generation) = generation
        {
            generation
                .observed_chats
                .lock()
                .expect("chat observation poisoned")
                .insert(member.native.clone());
        }
        if self.is_draining() {
            return self
                .settle(
                    record,
                    Disposition::NotStarted,
                    Some("gatewayDraining".into()),
                    None,
                    true,
                )
                .await;
        }
        record.coverage = switched.then(|| {
            handoff
                .as_ref()
                .map_or(Coverage::Native, |handoff| handoff.coverage)
        });
        if let Err(error) = self.attribute_wait(&record, &member.native, request).await {
            return self
                .settle(
                    record,
                    Disposition::NotStarted,
                    Some(error.to_string()),
                    None,
                    true,
                )
                .await;
        }
        let note = match handoff {
            Some(handoff) => match self.place_handoff(&member, handoff).await {
                Ok(note) => note,
                Err(error) => {
                    return self
                        .settle(
                            record,
                            Disposition::NotStarted,
                            Some(format!("handoffNotDelivered: {error:#}")),
                            None,
                            true,
                        )
                        .await;
                }
            },
            None => None,
        };
        record.disposition = Disposition::Sending;
        if let Err(error) = self.chats.store.update_input(&record).await {
            tracing::warn!(%error, %chat, "chat input could not record its send attempt");
            record.disposition = Disposition::Claimed;
            return reply(&record);
        }
        let sent = self
            .dispatch_start(&record, &member, &cwd, &target, request, note, policy)
            .await;
        self.settle_sent(record, sent).await
    }

    async fn place_handoff(
        &self,
        member: &Member,
        handoff: Handoff,
    ) -> anyhow::Result<Option<String>> {
        match handoff.delivery {
            Delivery::Items(items) => {
                self.call_control(
                    "thread/inject_items",
                    json!({"threadId": member.native, "items": items}),
                )
                .await?;
                if member.state == MemberState::Resumable {
                    self.chats
                        .store
                        .cover(&member.native, handoff.through)
                        .await?;
                }
                Ok(None)
            }
            Delivery::Note(note) => Ok(Some(note)),
            Delivery::SessionContext { history, note } => {
                self.chats
                    .store
                    .carry(&member.chat, &member.native, history)
                    .await?;
                Ok(Some(note))
            }
        }
    }

    async fn settle_sent(self: &Arc<Self>, record: InputRecord, sent: Sent) -> Value {
        let accepted = if record.mode == Some(InputMode::Steer) {
            Disposition::Delivered
        } else {
            Disposition::Accepted
        };
        match sent {
            Sent::Accepted(turn) => self.settle(record, accepted, None, Some(turn), false).await,
            Sent::NotStarted { reason, retryable } => {
                self.settle(
                    record,
                    Disposition::NotStarted,
                    Some(reason),
                    None,
                    retryable,
                )
                .await
            }
            Sent::Unknown(reason) => {
                let mut record = record;
                record.disposition = Disposition::Unknown;
                record.reason = Some(reason.clone());
                let settled = self
                    .settle(
                        record.clone(),
                        Disposition::Unknown,
                        Some(reason),
                        None,
                        false,
                    )
                    .await;
                self.spawn_chat_reconcile(record);
                settled
            }
        }
    }

    async fn settle(
        &self,
        mut record: InputRecord,
        disposition: Disposition,
        reason: Option<String>,
        turn: Option<String>,
        retryable: bool,
    ) -> Value {
        record.disposition = disposition;
        record.reason = reason;
        record.retryable = retryable;
        if turn.is_some() {
            record.turn_id = turn;
        }
        let retire = disposition == Disposition::NotStarted
            && record.provider == Some(Harness::Codex)
            && record.mode == Some(InputMode::Start)
            && record.member.as_ref().is_some_and(|id| id != &record.chat);
        let _guard = if retire {
            Some(self.chats.lock(&record.chat).await)
        } else {
            None
        };
        if let Err(error) = self.chats.store.update_input(&record).await {
            tracing::warn!(%error, chat = %record.chat, input = %record.input_id, "chat input outcome was not recorded");
            record.disposition = Disposition::Unknown;
            record.reason = Some(EVIDENCE_UNAVAILABLE.into());
        } else if retire
            && let Some(native) = &record.member
            && let Err(error) = self.retire_unstarted(&record.chat, native).await
        {
            tracing::warn!(%error, %native, "failed to retire an unused Codex execution");
        }
        reply(&record)
    }

    pub(super) async fn retire_unstarted(&self, chat: &str, member: &str) -> anyhow::Result<()> {
        if self.chats.store.discard_unstarted(chat, member).await? {
            if let Some(generation) = self.control.current() {
                generation
                    .observed_chats
                    .lock()
                    .expect("chat observation poisoned")
                    .remove(member);
            }
            if self.inference_router.get().is_some()
                && let Err(error) =
                    super::super::conversation_routes::write_route(self, member, None).await
            {
                tracing::warn!(%member, reason=%error.message, "failed to clear a retired conversation route");
            }
            if let Err(error) = self
                .call_control("thread/delete", json!({"threadId": member}))
                .await
            {
                tracing::warn!(%error, %member, "a retired Codex execution kept its native thread");
            }
        }
        Ok(())
    }

    async fn create_member(
        &self,
        chat: &str,
        cwd: &str,
        target: &Target,
        request: &SubmitRequest,
    ) -> Result<(Member, Option<Value>), String> {
        let selection = target
            .selection
            .as_ref()
            .ok_or("memberUnavailable: a new execution needs a saved selection")?;
        let compat = target
            .compat
            .clone()
            .ok_or("memberUnavailable: the saved target is unknown")?;
        let provider = compat
            .split_once(':')
            .map_or("openai", |(_, provider)| provider);
        let (native, state, policy) = match selection.provider {
            Harness::Codex => {
                let policy = self.codex_member_policy(chat, target.origin).await?;
                let mut params = json!({
                    "cwd": cwd,
                    "model": selection.model,
                    "approvalPolicy": policy["approvalPolicy"],
                    "sandbox": sandbox_mode(&policy["sandboxPolicy"])?,
                });
                if request.read_only() {
                    params["approvalPolicy"] = json!("never");
                    params["sandbox"] = json!("read-only");
                }
                if provider != "openai" {
                    params["modelProvider"] = json!(provider);
                }
                let started = self
                    .call_control("thread/start", params)
                    .await
                    .map_err(|error| format!("memberUnavailable: {error:#}"))?;
                let thread = started
                    .pointer("/thread/id")
                    .and_then(Value::as_str)
                    .ok_or("memberUnavailable: Codex returned no thread")?;
                (thread.to_owned(), MemberState::Minted, Some(policy))
            }
            Harness::Claude => {
                let agent = self
                    .claude_agent()
                    .ok_or("memberUnavailable: Claude is not running")?;
                let session = agent
                    .mint_session()
                    .await
                    .map_err(|error| format!("memberUnavailable: {error:#}"))?;
                let thread = crate::providers::claude::claude_thread_id(&session);
                agent
                    .record_initial_selection(
                        &thread,
                        cwd,
                        &crate::providers::claude::ClaudeSelection {
                            model: selection.model.clone(),
                            effort: selection
                                .effort
                                .as_deref()
                                .map(super::super::claude_effort_wire_value),
                            fast: selection.service_tier.as_deref() == Some("fast"),
                        },
                        request.account(),
                    )
                    .await
                    .map_err(|error| format!("memberUnavailable: {error:#}"))?;
                (thread, MemberState::Minted, None)
            }
            Harness::Antigravity => {
                let provider = self
                    .antigravity()
                    .ok_or("memberUnavailable: Antigravity is unavailable")?;
                let mut params = json!({"model": selection.native_model(), "cwd": cwd});
                if let Some(effort) = &selection.effort {
                    params["config"] = json!({"model_reasoning_effort": effort});
                }
                let started = provider
                    .start_thread(&params)
                    .await
                    .map_err(|error| format!("memberUnavailable: {}", error.message))?;
                let thread = started
                    .pointer("/thread/id")
                    .and_then(Value::as_str)
                    .ok_or("memberUnavailable: Antigravity returned no conversation")?;
                (thread.to_owned(), MemberState::Resumable, None)
            }
        };
        let member = Member {
            native,
            chat: chat.to_owned(),
            harness: selection.provider,
            model_provider: Some(compat),
            state,
            coverage: 0,
        };
        self.chats
            .store
            .add_member(member.clone())
            .await
            .map_err(|error| format!("memberUnavailable: {error:#}"))?;
        Ok((member, policy))
    }

    async fn codex_member_policy(&self, chat: &str, origin: Harness) -> Result<Value, String> {
        if origin != Harness::Codex {
            return Ok(
                json!({"approvalPolicy":"never","sandboxPolicy":{"type":"dangerFullAccess"}}),
            );
        }
        self.codex_thread_access(chat).await
    }

    #[allow(clippy::too_many_arguments)]
    async fn dispatch_start(
        self: &Arc<Self>,
        record: &InputRecord,
        member: &Member,
        cwd: &str,
        target: &Target,
        request: &SubmitRequest,
        note: Option<String>,
        policy: Option<Value>,
    ) -> Sent {
        let mut params = json!({
            "threadId": member.native,
            "input": request.input,
            "clientUserMessageId": record.native_client_id(),
            "cwd": cwd,
        });
        if let Some(selection) = &target.selection {
            params["model"] = json!(selection.native_model());
            if let Some(effort) = &selection.effort {
                params["effort"] = json!(effort);
            }
        }
        let full = target.selection.as_ref().filter(|_| !target.legacy);
        match member.harness {
            Harness::Codex => {
                let context = request.codex_context();
                if !context.is_empty() {
                    params["additionalContext"] = Value::Object(context);
                }
                if let Some(selection) = full {
                    params["serviceTier"] = json!(selection.service_tier);
                    if let Some(summary) = &selection.summary {
                        params["summary"] = json!(summary);
                    }
                }
                let access = match self
                    .codex_access(&record.chat, member, request.read_only(), policy)
                    .await
                {
                    Ok(access) => access,
                    Err(reason) => return Sent::not_started(reason, true),
                };
                if let Some(policy) = &access.policy {
                    params["approvalPolicy"] = policy["approvalPolicy"].clone();
                    params["sandboxPolicy"] = policy["sandboxPolicy"].clone();
                }
                for (key, value) in [
                    ("cyberAccessProgram", &request.cyber_access_program),
                    ("collaborationMode", &request.collaboration_mode),
                ] {
                    if let Some(value) = value {
                        params[key] = value.clone();
                    }
                }
                let sent = match self.job_start_codex_input(params).await {
                    Ok(response) => accepted_turn(&response, "Codex"),
                    Err(error) => codex_failure(&error),
                };
                if access.restores
                    && matches!(sent, Sent::Accepted(_))
                    && let Err(error) = self.chats.store.clear_access_override(&member.native).await
                {
                    tracing::warn!(%error, member = %member.native, "a restored Codex access policy kept its override record");
                }
                sent
            }
            Harness::Claude => {
                if let Some(note) = request.context_note(note) {
                    params["additionalContext"] = json!({
                        (crate::chats::SWITCH_CONTEXT): {"kind":"application","value":note}
                    });
                }
                if let Some(account) = request.account() {
                    params["claudeAccount"] = json!(account);
                }
                if let Some(tier) = full.and_then(|selection| selection.service_tier.clone()) {
                    params["serviceTier"] = json!(tier);
                }
                let object = admission_request(record, &params);
                let _admission = match self.admit_request(Some("turn/start"), &object) {
                    Ok(admission) => admission,
                    Err(error) => return Sent::not_started(format!("admission: {error:#}"), true),
                };
                match self.claude_turn_start(&params).await {
                    Ok(response) => accepted_turn(&response, "Claude"),
                    Err(error)
                        if error.code == RpcCode::ServerBusy
                            && error.proves_input_refusal()
                            && self.member_activity(member).await == Activity::Background =>
                    {
                        Sent::not_started(BACKGROUND_WORK, true)
                    }
                    Err(error) => provider_failure(&error),
                }
            }
            Harness::Antigravity => {
                let mut context = request.additional_context.clone().unwrap_or_default();
                if let Some(note) = note {
                    context.insert(
                        crate::chats::SWITCH_CONTEXT.into(),
                        json!({"kind":"application","value":note}),
                    );
                }
                if !context.is_empty() {
                    params["additionalContext"] = Value::Object(context);
                }
                let Some(provider) = self.antigravity().cloned() else {
                    return Sent::not_started("providerUnavailable", false);
                };
                let object = admission_request(record, &params);
                let _admission = match self.admit_request(Some("turn/start"), &object) {
                    Ok(admission) => admission,
                    Err(error) => return Sent::not_started(format!("admission: {error:#}"), true),
                };
                let mut turn_request =
                    match crate::providers::antigravity::TurnRequest::from_params(&params) {
                        Ok(turn_request) => turn_request,
                        Err(error) => {
                            return Sent::not_started(
                                format!("invalidInput: {}", error.message),
                                false,
                            );
                        }
                    };
                turn_request.session_context = self.antigravity_turn_context(&member.native).await;
                match provider.start_turn(turn_request, |_, _| {}).await {
                    Ok(response) => accepted_turn(&response, "Antigravity"),
                    Err(error) => provider_failure(&error),
                }
            }
        }
    }

    async fn codex_access(
        &self,
        chat: &str,
        member: &Member,
        read_only: bool,
        created: Option<Value>,
    ) -> Result<CodexAccess, String> {
        let store = &self.chats.store;
        let unavailable = |error: anyhow::Error| format!("accessUnavailable: {error:#}");
        let saved = store
            .access_override(&member.native)
            .await
            .map_err(unavailable)?;
        if read_only {
            if saved.is_none() {
                let current = match created {
                    Some(policy) => policy,
                    None => self.codex_thread_access(&member.native).await?,
                };
                if !is_read_only_access(&current) {
                    store
                        .keep_access_override(chat, &member.native, &current)
                        .await
                        .map_err(unavailable)?;
                }
            }
            return Ok(CodexAccess {
                policy: Some(json!({"approvalPolicy":"never","sandboxPolicy":{"type":"readOnly"}})),
                restores: false,
            });
        }
        if let Some(restore) = saved {
            if is_read_only_access(&self.codex_thread_access(&member.native).await?) {
                return Ok(CodexAccess {
                    policy: Some(restore),
                    restores: true,
                });
            }
            store
                .clear_access_override(&member.native)
                .await
                .map_err(unavailable)?;
        }
        Ok(CodexAccess {
            policy: created,
            restores: false,
        })
    }

    async fn codex_thread_access(&self, native: &str) -> Result<Value, String> {
        let resumed = self
            .call_control(
                "thread/resume",
                json!({"threadId": native, "excludeTurns": true}),
            )
            .await
            .map_err(|error| format!("memberUnavailable: {error:#}"))?;
        match (resumed.get("approvalPolicy"), resumed.get("sandbox")) {
            (Some(approval), Some(sandbox)) if !approval.is_null() && sandbox.is_object() => {
                Ok(json!({"approvalPolicy": approval, "sandboxPolicy": sandbox}))
            }
            _ => Err(
                "memberUnavailable: the Codex execution did not report its access policy".into(),
            ),
        }
    }

    async fn apply_chat_route(&self, member: &Member, route: Option<String>) -> Result<(), String> {
        if member.harness == Harness::Antigravity {
            return super::super::conversation_routes::set(self, &member.native, route)
                .await
                .map(|_| ())
                .map_err(|error| format!("routeUnavailable: {}", error.message));
        }
        if route.is_none() && self.inference_router.get().is_none() {
            return Ok(());
        }
        let matches = |snapshot: &Value| {
            snapshot["routes"].is_object() && snapshot["routes"][&member.native] == json!(route)
        };
        let choices = self
            .chat_route_choices()
            .await
            .map_err(|error| format!("routeUnavailable: {}", error.message))?;
        if matches(&choices) {
            return Ok(());
        }
        let applied =
            match super::super::conversation_routes::set(self, &member.native, route.clone()).await
            {
                Ok(applied) => applied,
                Err(error)
                    if error.code == "conversation_busy"
                        && self.member_activity(member).await == Activity::Background =>
                {
                    return Err(BACKGROUND_WORK.into());
                }
                Err(error) => return Err(format!("routeUnavailable: {}", error.message)),
            };
        if !matches(&applied) {
            return Err("routeUnavailable: The router did not confirm the requested route".into());
        }
        Ok(())
    }

    async fn catalog_knows(&self, harness: Harness, model: &str) -> bool {
        match harness {
            Harness::Claude => {
                crate::wire::gateway::validate_model_name(model).is_ok()
                    && self.claude_model_provider(model).is_some()
            }
            Harness::Antigravity => self.antigravity().is_some_and(|_| {
                crate::providers::antigravity::valid_model_id(
                    model.strip_prefix("antigravity/").unwrap_or(model),
                )
            }),
            Harness::Codex => self
                .model_list(json!({"includeHidden": true}))
                .await
                .ok()
                .and_then(|page| page["data"].as_array().cloned())
                .is_some_and(|rows| {
                    rows.iter().any(|row| {
                        row["agentProvider"].as_str().unwrap_or("codex") == "codex"
                            && (row["model"] == model || row["id"] == model)
                    })
                }),
        }
    }

    pub(in crate::gateway) async fn chat_items(
        &self,
        member: &str,
        turn: Option<&str>,
        direction: &str,
        cursor: Option<String>,
        limit: u32,
    ) -> anyhow::Result<Value> {
        let mut params = json!({"threadId": member, "sortDirection": direction, "limit": limit, "cursor": cursor});
        if let Some(turn) = turn {
            params["turnId"] = json!(turn);
        }
        let mut page = self
            .cluster_history_page("thread/items/list", params)
            .await?;
        self.project_inputs(member, &mut page).await;
        Ok(page)
    }

    fn spawn_chat_reconcile(self: &Arc<Self>, mut record: InputRecord) {
        let gateway = Arc::clone(self);
        self.command_tasks
            .spawn("chat input reconcile", async move {
                for delay in RECONCILE_DELAYS {
                    tokio::time::sleep(Duration::from_secs(delay)).await;
                    let _guard = gateway.chats.lock(&record.chat).await;
                    match gateway.reconcile_chat_input(record.clone()).await {
                        Ok(true) => return Ok(()),
                        Ok(false) => {}
                        Err(error) => tracing::warn!(%error, chat = %record.chat, "could not check input evidence"),
                    }
                }
                let _guard = gateway.chats.lock(&record.chat).await;
                record.disposition = Disposition::Unknown;
                record.reason = Some(EVIDENCE_UNAVAILABLE.into());
                gateway.chats.store.update_input(&record).await?;
                gateway.publish_hold_change(&record.chat).await;
                Ok(())
            });
    }

    async fn publish_hold_change(&self, chat: &str) {
        self.publish_chat_queue_changed(chat);
        if let Ok(header) = self.chat_header(chat).await {
            self.publish_chat_changed(&header);
        }
    }

    pub(super) async fn recheck_hold(&self, chat: &str) -> anyhow::Result<bool> {
        let Some(record) = self.chats.store.input_hold(chat).await? else {
            return Ok(false);
        };
        if !self.reconcile_chat_input(record).await? {
            return Ok(true);
        }
        self.publish_hold_change(chat).await;
        Ok(false)
    }

    pub(super) async fn reconcile_chat_inputs(self: &Arc<Self>) -> anyhow::Result<()> {
        for mut record in self.chats.store.unresolved_inputs().await? {
            match record.disposition {
                Disposition::Claimed => {
                    record.disposition = Disposition::NotStarted;
                    record.reason = Some("gatewayRestartedBeforeSend".into());
                    record.retryable = true;
                    self.chats.store.update_input(&record).await?;
                }
                _ => self.spawn_chat_reconcile(record),
            }
        }
        Ok(())
    }

    async fn reconcile_chat_input(&self, mut record: InputRecord) -> anyhow::Result<bool> {
        let (Some(native), Some(harness)) = (record.member.clone(), record.provider) else {
            return Ok(false);
        };
        let client_id = record.native_client_id();
        let found = match harness {
            Harness::Codex => self
                .job_read_codex_acceptance(&native, &client_id)
                .await
                .map(|accepted| accepted.map(|accepted| accepted.turn_id)),
            Harness::Claude | Harness::Antigravity => {
                self.find_input_turn(&native, &client_id).await
            }
        };
        let mut retire = false;
        if let Ok(Some(turn)) = found {
            if record.mode == Some(InputMode::Steer) && record.turn_id.as_ref() != Some(&turn) {
                return Ok(false);
            }
            record.disposition = if record.mode == Some(InputMode::Steer) {
                Disposition::Delivered
            } else if self.is_draining() {
                Disposition::Recovering
            } else {
                Disposition::Accepted
            };
            record.turn_id = Some(turn);
            record.reason = None;
        } else {
            let Some(member) = self
                .chat_members(&record.chat)
                .await?
                .into_iter()
                .find(|m| m.native == native)
            else {
                return Ok(false);
            };
            if member.harness == Harness::Codex
                && member.state == MemberState::Minted
                && native != record.chat
            {
                if self.observed_codex_turn(&native).await.is_some() {
                    return Ok(false);
                }
                retire = if found.is_ok() {
                    match self.call_control("thread/turns/list",json!({
                        "threadId":native, "limit":1, "sortDirection":"desc","itemsView":"notLoaded"
                    })).await {
                        Ok(page)=>page["data"].as_array().is_some_and(Vec::is_empty) && page.get("nextCursor")==Some(&Value::Null),
                        Err(error)=>crate::gateway::control::is_unmaterialized_turns_error(&native,&error),
                    }
                } else {
                    self.call_control(
                        "thread/read",
                        json!({"threadId":native,"includeTurns":false}),
                    )
                    .await
                    .is_err_and(|e| {
                        e.downcast_ref::<crate::runtime::rpc::ThreadNotFound>()
                            .is_some_and(|missing| missing.absent)
                    })
                };
                if !retire {
                    return Ok(false);
                }
            } else if found.is_err() {
                return Ok(false);
            } else if harness == Harness::Codex && record.mode == Some(InputMode::Start) {
                if !matches!(self.current_codex_turn(&native).await, Ok(None)) {
                    return Ok(false);
                }
            } else if !self.member_activity(&member).await.accepts_start() {
                return Ok(false);
            }
            if harness == Harness::Codex && record.mode == Some(InputMode::Start) {
                self.clear_unaccepted_input(&native, &client_id).await?;
            }
            record.disposition = Disposition::Unknown;
            record.reason = Some(INACTIVE_UNKNOWN.into());
        }
        self.chats.store.update_input(&record).await?;
        if retire {
            self.retire_unstarted(&record.chat, &native).await?;
        }
        self.request_chat_drain(&record.chat);
        Ok(true)
    }

    async fn find_input_turn(
        &self,
        native: &str,
        client_id: &str,
    ) -> anyhow::Result<Option<String>> {
        let mut cursor = None;
        for _ in 0..EVIDENCE_PAGES {
            let page = self
                .chat_items(native, None, "desc", cursor.clone(), EVIDENCE_PAGE)
                .await?;
            let entries = page["data"]
                .as_array()
                .ok_or_else(|| anyhow::anyhow!("missing history evidence"))?;
            for entry in entries {
                let item = &entry["item"];
                if item["type"] == "userMessage"
                    && (item["clientId"] == client_id || item["clientUserMessageId"] == client_id)
                {
                    return entry["turnId"]
                        .as_str()
                        .filter(|id| !id.is_empty())
                        .map(|id| Some(id.to_owned()))
                        .ok_or_else(|| anyhow::anyhow!("missing accepted turn identity"));
                }
            }
            cursor = page["nextCursor"].as_str().map(str::to_owned);
            if cursor.is_none() {
                return Ok(None);
            }
        }
        anyhow::bail!("delivery evidence exceeds the search window")
    }
}

fn is_read_only_access(policy: &Value) -> bool {
    policy["approvalPolicy"] == "never" && policy["sandboxPolicy"]["type"] == "readOnly"
}

fn transient(chat: &str, request: &SubmitRequest, disposition: Disposition, reason: &str) -> Value {
    json!({"threadId":chat,"inputId":request.input_id,"disposition":disposition,"reason":reason,"message":delivery_message(disposition, reason)})
}

fn admission_request(record: &InputRecord, params: &Value) -> Map<String, Value> {
    Map::from_iter([
        (
            "id".to_owned(),
            json!(format!(
                "chat-input:{}:{}",
                record.chat,
                record.native_client_id()
            )),
        ),
        ("method".to_owned(), json!("turn/start")),
        ("params".to_owned(), params.clone()),
    ])
}

fn accepted_turn(response: &Value, provider: &str) -> Sent {
    match response.pointer("/turn/id").and_then(Value::as_str) {
        Some(turn) if !turn.is_empty() => Sent::Accepted(turn.to_owned()),
        _ => Sent::Unknown(format!("{provider} accepted without a turn identity")),
    }
}

fn check_common(request: &SubmitRequest, harness: Harness, cwd: &str) -> Result<(), Refusal> {
    if request
        .constraints
        .as_ref()
        .and_then(|constraints| constraints.cwd.as_deref())
        .is_some_and(|required| required != cwd)
    {
        return Err(Refusal(
            "cwdMismatch",
            "the conversation runs in another directory".into(),
        ));
    }
    if harness != Harness::Codex
        && (request.cyber_access_program.is_some() || request.collaboration_mode.is_some())
    {
        return Err(Refusal(
            "unsupportedForHarness",
            "cyberAccessProgram and collaborationMode need a Codex execution".into(),
        ));
    }
    Ok(())
}

fn check_start(request: &SubmitRequest, harness: Harness, cwd: &str) -> Result<(), Refusal> {
    check_common(request, harness, cwd)?;
    if request.read_only() && harness != Harness::Codex {
        return Err(Refusal(
            "accessIncompatible",
            "only a Codex execution can enforce a read-only sandbox".into(),
        ));
    }
    if request.account().is_some() && harness != Harness::Claude {
        return Err(Refusal(
            "accountIncompatible",
            "a Claude account constraint cannot apply to this harness".into(),
        ));
    }
    Ok(())
}

fn sandbox_mode(policy: &Value) -> Result<&'static str, String> {
    match policy["type"].as_str() {
        Some("dangerFullAccess") => Ok("danger-full-access"),
        Some("workspaceWrite") => Ok("workspace-write"),
        Some("readOnly") => Ok("read-only"),
        _ => Err(
            "memberUnavailable: the original sandbox cannot be reproduced for a new execution"
                .into(),
        ),
    }
}

fn transient_code(code: RpcCode) -> bool {
    matches!(code, RpcCode::ServerBusy | RpcCode::Capacity)
}

fn codex_failure(error: &anyhow::Error) -> Sent {
    if let Some(refused) = error.downcast_ref::<crate::gateway::agent_jobs_codex::StartNotSent>() {
        return Sent::not_started(format!("notSent: {refused}"), true);
    }
    match crate::gateway::control::NativeRejection::refused_input(error) {
        Some(rejection) if rejection.input_error_kind() == Some("turnNotRunning") => {
            Sent::not_started("turnNotRunning", false)
        }
        Some(rejection) => Sent::not_started(
            format!("nativeRejected: {}", rejection.message),
            transient_code(rejection.code),
        ),
        None => Sent::Unknown(format!("{error:#}")),
    }
}

fn provider_failure(error: &RpcError) -> Sent {
    if !error.proves_input_refusal() {
        Sent::Unknown(error.message.clone())
    } else if error.input_error_kind() == Some("turnNotRunning") {
        Sent::not_started("turnNotRunning", false)
    } else {
        Sent::not_started(
            format!("providerRejected: {}", error.message),
            transient_code(error.code),
        )
    }
}

#[cfg(test)]
pub(in crate::gateway) fn test_request(thread: &str, input: &str) -> SubmitRequest {
    SubmitRequest::new(
        thread,
        input,
        json!([{"type":"text","text":"hello"}]),
        IfActive::Queue,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn constrained(access: &str, cwd: Option<&str>, account: Option<&str>) -> SubmitRequest {
        let mut request = test_request("t", "run-1");
        request.constraints = Some(Constraints {
            access: access.into(),
            cwd: cwd.map(str::to_owned),
            account: account.map(str::to_owned),
            legacy_selection: None,
        });
        request
    }

    #[test]
    fn only_a_proven_ended_turn_is_a_late_steer_refusal() {
        let mut error = RpcError::turn_not_running("ended", "thread", Some("turn"));
        assert!(
            matches!(provider_failure(&error), Sent::NotStarted { reason, retryable: false } if reason == "turnNotRunning")
        );
        let mut request = SubmitRequest::new("thread", "wait:1", json!([]), IfActive::Steer);
        let producer = crate::gateway::agent_waits::PRODUCER;
        assert!(matches!(
            provider_failure(&error).steer_result(producer, &request),
            Sent::NotStarted {
                retryable: true,
                ..
            }
        ));
        assert!(matches!(
            provider_failure(&error).steer_result("operator", &request),
            Sent::NotStarted {
                retryable: false,
                ..
            }
        ));
        request.expected_turn_id = Some("turn".into());
        assert!(matches!(
            provider_failure(&error).steer_result(producer, &request),
            Sent::NotStarted {
                retryable: false,
                ..
            }
        ));
        error.code = RpcCode::Internal;
        request.expected_turn_id = None;
        assert!(matches!(
            provider_failure(&error).steer_result(producer, &request),
            Sent::Unknown(_)
        ));
    }

    #[test]
    fn start_constraints_refuse_targets_that_cannot_honor_them() {
        let read_only = constrained(READ_ONLY, Some("/work"), None);
        assert!(check_start(&read_only, Harness::Codex, "/work").is_ok());
        for harness in [Harness::Claude, Harness::Antigravity] {
            assert_eq!(
                check_start(&read_only, harness, "/work").unwrap_err().0,
                "accessIncompatible"
            );
        }
        assert_eq!(
            check_start(&read_only, Harness::Codex, "/other")
                .unwrap_err()
                .0,
            "cwdMismatch"
        );
        let account = constrained(FULL_ACCESS, None, Some("work"));
        assert!(check_start(&account, Harness::Claude, "/work").is_ok());
        assert_eq!(
            check_start(&account, Harness::Codex, "/work")
                .unwrap_err()
                .0,
            "accountIncompatible"
        );
        let mut cyber = test_request("t", "run-2");
        cyber.cyber_access_program = Some(json!({"id":"p"}));
        assert!(check_start(&cyber, Harness::Codex, "/work").is_ok());
        assert_eq!(
            check_start(&cyber, Harness::Claude, "/work").unwrap_err().0,
            "unsupportedForHarness"
        );
    }

    #[test]
    fn fingerprints_ignore_revision_and_retry_fields_but_see_content() {
        let first = test_request("t", "run-1");
        let mut retried = first.clone();
        retried.expected_revision = Some(9);
        retried.retry_attempt = Some(1);
        assert_eq!(first.fingerprint(), retried.fingerprint());
        let mut changed = first.clone();
        changed.input = json!([{"type":"text","text":"other"}]);
        assert_ne!(first.fingerprint(), changed.fingerprint());
        let mut steer = first.clone();
        steer.expected_turn_id = Some("turn".into());
        assert!(steer.validate().is_err());
        steer.if_active = IfActive::Steer;
        assert!(steer.validate().is_ok());
    }

    #[test]
    fn only_typed_rejections_prove_that_nothing_started() {
        let rejection = |wire| anyhow::Error::new(crate::gateway::control::NativeRejection(wire));
        let busy = rejection(json!({"code":-32001,"message":"overloaded"}));
        assert!(matches!(
            codex_failure(&anyhow::Error::msg(busy.to_string())),
            Sent::Unknown(_)
        ));
        assert!(matches!(
            codex_failure(&busy),
            Sent::NotStarted { retryable, .. } if retryable == transient_code(RpcCode::from(-32001))
        ));
        for wire in [
            json!({"code":-32603,"message":"internal"}),
            json!({"code":-32001,"data":{"kind":"inputDeliveryUncertain"}}),
        ] {
            assert!(matches!(codex_failure(&rejection(wire)), Sent::Unknown(_)));
        }
        let rejected = rejection(json!({"code":-32600,"message":"bad"}));
        assert!(matches!(
            codex_failure(&rejected),
            Sent::NotStarted {
                retryable: false,
                ..
            }
        ));
        let timeout = anyhow::Error::msg("late").context("codex internal JSON-RPC timed out");
        assert!(matches!(codex_failure(&timeout), Sent::Unknown(_)));
        let uncertain = RpcError::new(RpcCode::Unavailable, "unread").with_data(
            crate::rpc::error::RpcData::Kind(crate::rpc::error::ErrorKind::InputDeliveryUncertain),
        );
        assert!(matches!(provider_failure(&uncertain), Sent::Unknown(_)));
        assert!(matches!(
            provider_failure(&RpcError::new(RpcCode::Internal, "panic")),
            Sent::Unknown(_)
        ));
        assert!(matches!(
            provider_failure(&RpcError::new(RpcCode::Capacity, "full")),
            Sent::NotStarted {
                retryable: true,
                ..
            }
        ));
        assert!(matches!(
            provider_failure(&RpcError::new(RpcCode::InvalidParams, "bad")),
            Sent::NotStarted {
                retryable: false,
                ..
            }
        ));
        assert!(matches!(
            provider_failure(&RpcError::new(RpcCode::Unavailable, "gone")),
            Sent::Unknown(_)
        ));
        let refused = anyhow::Error::new(crate::gateway::agent_jobs_codex::StartNotSent(
            "the gateway is draining".into(),
        ));
        assert!(matches!(
            codex_failure(&refused),
            Sent::NotStarted {
                retryable: true,
                ..
            }
        ));
    }

    #[test]
    fn replies_mark_only_retryable_non_starts() {
        let mut record = InputRecord {
            chat: "c".into(),
            producer: "operator".into(),
            input_id: "i".into(),
            fingerprint: "f".into(),
            disposition: Disposition::NotStarted,
            attempt: 1,
            revision: Some(2),
            member: None,
            provider: Some(Harness::Codex),
            mode: Some(InputMode::Start),
            turn_id: None,
            reason: Some("gatewayDraining".into()),
            coverage: None,
            retryable: true,
            access: None,
            account: None,
            selection: None,
        };
        assert_eq!(reply(&record)["retryable"], true);
        record.disposition = Disposition::Unknown;
        assert!(reply(&record).get("retryable").is_none());
        record.disposition = Disposition::NotStarted;
        record.retryable = false;
        assert!(reply(&record).get("retryable").is_none());
    }

    #[test]
    fn context_notes_keep_every_entry_and_the_handoff() {
        let mut request = test_request("t", "i");
        request.additional_context = Some(Map::from_iter([(
            "mode".to_owned(),
            json!({"kind":"application","value":"Plan first"}),
        )]));
        assert_eq!(
            request
                .context_note(Some("Earlier turns".into()))
                .as_deref(),
            Some("Plan first\n\nEarlier turns")
        );
        assert_eq!(test_request("t", "i").context_note(None), None);
    }

    #[tokio::test]
    async fn a_delivery_the_chat_accepted_settles_its_obligation() {
        let gateway = crate::test_support::TestGateway::new();
        gateway
            .chats
            .store
            .save_selection(crate::chats::store::SaveRequest {
                chat: "chat-1".into(),
                cwd: "/work".into(),
                origin: Harness::Codex,
                origin_model_provider: Some("codex:openai".into()),
                request_id: "save-1".into(),
                fingerprint: "save".into(),
                expected_revision: 0,
                selection: Selection {
                    provider: Harness::Claude,
                    model: "sonnet".into(),
                    effort: None,
                    route: None,
                    service_tier: None,
                    summary: None,
                },
                target: Some("claude:claude".into()),
                switched: true,
            })
            .await
            .unwrap();
        for (input_id, disposition, mode) in [
            ("job-1:completion", Disposition::Accepted, InputMode::Start),
            (
                "job-2:completion",
                Disposition::Recovering,
                InputMode::Start,
            ),
            ("job-3:completion", Disposition::Delivered, InputMode::Steer),
        ] {
            let request = SubmitRequest::new(
                "chat-1",
                input_id,
                json!([{"type":"text","text":"Child finished."}]),
                IfActive::Steer,
            );
            gateway
                .chats
                .store
                .claim(InputRecord {
                    chat: "chat-1".into(),
                    producer: "agent-delivery".into(),
                    input_id: input_id.into(),
                    fingerprint: request.fingerprint(),
                    disposition,
                    attempt: 1,
                    revision: Some(1),
                    member: Some("chat-1".into()),
                    provider: Some(Harness::Codex),
                    mode: Some(mode),
                    turn_id: Some("turn-1".into()),
                    reason: None,
                    coverage: None,
                    retryable: false,
                    access: None,
                    account: None,
                    selection: None,
                })
                .await
                .unwrap();
            let receipt = gateway
                .deliver_chat_input("chat-1", input_id, "Child finished.")
                .await
                .unwrap();
            assert_eq!(receipt["deliveryState"]["kind"], "accepted", "{input_id}");
        }
    }

    #[tokio::test]
    async fn duplicates_resolve_before_selection_and_refusals_stay_durable() {
        let gateway = crate::test_support::TestGateway::new();
        gateway
            .chats
            .store
            .save_selection(crate::chats::store::SaveRequest {
                chat: "chat-1".into(),
                cwd: "/work".into(),
                origin: Harness::Codex,
                origin_model_provider: Some("codex:openai".into()),
                request_id: "save-1".into(),
                fingerprint: "save".into(),
                expected_revision: 0,
                selection: Selection {
                    provider: Harness::Claude,
                    model: "sonnet".into(),
                    effort: None,
                    route: None,
                    service_tier: None,
                    summary: None,
                },
                target: Some("claude:claude".into()),
                switched: true,
            })
            .await
            .unwrap();
        let request = test_request("chat-1", "input-1");
        gateway
            .chats
            .store
            .claim(InputRecord {
                chat: "chat-1".into(),
                producer: "operator".into(),
                input_id: "input-1".into(),
                fingerprint: request.fingerprint(),
                disposition: Disposition::Accepted,
                attempt: 1,
                revision: Some(1),
                member: Some("chat-1".into()),
                provider: Some(Harness::Codex),
                mode: Some(InputMode::Start),
                turn_id: Some("turn-1".into()),
                reason: None,
                coverage: None,
                retryable: false,
                access: None,
                account: None,
                selection: None,
            })
            .await
            .unwrap();
        let submit = |request: SubmitRequest| {
            let gateway = gateway.clone();
            async move {
                gateway
                    .submit_input("chat-1", "operator", request)
                    .await
                    .unwrap()
                    .reply
            }
        };
        let replay = submit(request.clone()).await;
        assert_eq!(
            (replay["disposition"].as_str(), replay["turnId"].as_str()),
            (Some("accepted"), Some("turn-1"))
        );
        let mut changed = request.clone();
        changed.input = json!([{"type":"text","text":"other"}]);
        assert_eq!(submit(changed).await["reason"], "inputChanged");
        let mut missing = test_request("chat-1", "input-2");
        missing.retry_attempt = Some(1);
        assert_eq!(submit(missing).await["disposition"], "missing");
        let mut stale = test_request("chat-1", "input-2");
        stale.expected_revision = Some(0);
        let conflict = submit(stale).await;
        assert_eq!(
            (
                conflict["disposition"].as_str(),
                conflict["revision"].as_u64()
            ),
            (Some("conflict"), Some(1))
        );
        assert!(
            gateway
                .chats
                .store
                .input("chat-1", "operator", "input-2")
                .await
                .unwrap()
                .is_none()
        );
        let mut legacy = test_request("chat-1", "input-3");
        legacy.constraints = Some(Constraints {
            access: FULL_ACCESS.into(),
            cwd: None,
            account: None,
            legacy_selection: Some(LegacySelection {
                provider: Harness::Codex,
                model: None,
                effort: None,
            }),
        });
        let blocked = submit(legacy.clone()).await;
        assert_eq!(blocked["disposition"], "blocked");
        assert!(
            blocked["reason"]
                .as_str()
                .unwrap()
                .starts_with("legacySelectionIncompatible")
        );
        assert_eq!(submit(legacy).await, blocked);
    }

    #[tokio::test]
    async fn a_chat_switched_within_its_harness_still_admits_legacy_runs() {
        let gateway = crate::test_support::TestGateway::new();
        gateway
            .chats
            .store
            .save_selection(crate::chats::store::SaveRequest {
                chat: "chat-1".into(),
                cwd: "/work".into(),
                origin: Harness::Codex,
                origin_model_provider: Some("codex:openai".into()),
                request_id: "save-1".into(),
                fingerprint: "save".into(),
                expected_revision: 0,
                selection: Selection {
                    provider: Harness::Codex,
                    model: "gpt-5.5".into(),
                    effort: Some("high".into()),
                    route: None,
                    service_tier: None,
                    summary: None,
                },
                target: Some("codex:openai".into()),
                switched: true,
            })
            .await
            .unwrap();
        let mut legacy = test_request("chat-1", "input-1");
        legacy.constraints = Some(Constraints {
            access: FULL_ACCESS.into(),
            cwd: None,
            account: None,
            legacy_selection: Some(LegacySelection {
                provider: Harness::Codex,
                model: None,
                effort: None,
            }),
        });
        let reply = gateway
            .submit_input("chat-1", "operator", legacy)
            .await
            .unwrap()
            .reply;
        assert!(
            !reply["reason"]
                .as_str()
                .unwrap_or_default()
                .starts_with("legacySelectionIncompatible"),
            "{reply}"
        );
    }

    #[tokio::test]
    async fn each_target_gets_exactly_what_it_missed() {
        const ORIGIN: &str = "11111111-2222-4333-8444-555555555555";
        const OTHER: &str = "22222222-2222-4333-8444-555555555555";
        let directory = tempfile::tempdir().unwrap();
        let gateway = crate::test_support::TestGateway::with_native_runtime(directory.path());
        let mut control = crate::test_support::FakeControl::attach(&gateway, 64)
            .await
            .requests;
        *gateway.control_init_result.lock().await = Some(json!({}));
        let injected = Arc::new(std::sync::Mutex::new(Vec::new()));
        let responder = {
            let gateway = gateway.clone();
            let injected = Arc::clone(&injected);
            tokio::spawn(async move {
                let entry = |turn: &str, text: &str| {
                    json!([
                        {"turnId":turn,"startedAtMs":2,"item":{"type":"agentMessage","id":format!("a-{turn}"),"text":format!("{text} answered")}},
                        {"turnId":turn,"startedAtMs":1,"item":{"type":"userMessage","id":format!("u-{turn}"),"content":[{"type":"text","text":text}]}},
                    ])
                };
                while let Some(raw) = control.recv().await {
                    let request: Value = serde_json::from_str(&raw).unwrap();
                    let params = &request["params"];
                    let result = match request["method"].as_str().unwrap() {
                        "thread/items/list" => {
                            let mut data = Vec::new();
                            let turns: &[(&str, &str)] = if params["threadId"] == ORIGIN {
                                &[("t3", "third"), ("t0", "before the first switch")]
                            } else {
                                &[("t2", "second"), ("stray", "never indexed")]
                            };
                            for (turn, text) in turns {
                                data.extend(entry(turn, text).as_array().unwrap().clone());
                            }
                            json!({"data":data,"nextCursor":null})
                        }
                        "thread/turns/list" => {
                            json!({"data":[{"id":"t2","status":"interrupted"}],"nextCursor":null})
                        }
                        "thread/inject_items" => {
                            injected.lock().unwrap().push(params.clone());
                            json!({})
                        }
                        _ => json!({}),
                    };
                    if let Some(id) = request["id"].as_str()
                        && let Some(reply) = gateway.control_requests.lock().unwrap().remove(id)
                    {
                        let _ = reply.send(Ok(result));
                    }
                }
            })
        };
        let selection = |provider, model: &str| Selection {
            provider,
            model: model.into(),
            effort: None,
            route: None,
            service_tier: None,
            summary: None,
        };
        let store = &gateway.chats.store;
        store
            .save_selection(crate::chats::store::SaveRequest {
                chat: ORIGIN.into(),
                cwd: "/work".into(),
                origin: Harness::Codex,
                origin_model_provider: Some("codex:openai".into()),
                request_id: "save".into(),
                fingerprint: "f".into(),
                expected_revision: 0,
                selection: selection(Harness::Codex, "gpt-b"),
                target: None,
                switched: true,
            })
            .await
            .unwrap();
        let other = Member {
            native: OTHER.into(),
            chat: ORIGIN.into(),
            harness: Harness::Codex,
            model_provider: Some("codex:other".into()),
            state: MemberState::Resumable,
            coverage: 0,
        };
        store.add_member(other).await.unwrap();
        store.observe_turn(ORIGIN, OTHER, "t2").await.unwrap();
        store.observe_turn(ORIGIN, ORIGIN, "t3").await.unwrap();
        let chat = store.chat(ORIGIN).await.unwrap().unwrap();
        let target = async |harness, model: &str, native: Option<&str>| Target {
            harness,
            origin: Harness::Codex,
            compat: None,
            selection: Some(selection(harness, model)),
            legacy: false,
            member: gateway
                .chat_members(ORIGIN)
                .await
                .unwrap()
                .into_iter()
                .find(|member| Some(member.native.as_str()) == native),
            applies_route: false,
        };

        let fresh = gateway
            .gather_handoff(&chat, &target(Harness::Claude, "opus", None).await)
            .await
            .unwrap()
            .unwrap();
        assert_eq!((fresh.coverage, fresh.through), (Coverage::Complete, 2));
        let Delivery::Note(note) = fresh.delivery else {
            panic!("Claude reads the conversation as a quoted note");
        };
        let places = [
            "before the first switch",
            "second",
            "This turn was stopped before it finished.",
            "third answered",
        ]
        .map(|text| note.rfind(text).unwrap_or_else(|| panic!("{text}: {note}")));
        assert!(places.is_sorted(), "{note}");
        assert!(!note.contains("never indexed"));

        let back = target(Harness::Codex, "gpt-b", Some(OTHER)).await;
        let handoff = gateway.gather_handoff(&chat, &back).await.unwrap().unwrap();
        let member = back.member.clone().unwrap();
        assert_eq!(gateway.place_handoff(&member, handoff).await.unwrap(), None);
        let sent = injected.lock().unwrap().pop().unwrap();
        assert_eq!(sent["threadId"], OTHER);
        let sent = sent["items"].to_string();
        assert!(
            sent.contains("third answered") && sent.contains("What happened after that is above")
        );
        assert!(!sent.contains("second") && !sent.contains("before the first switch"));
        let again = target(Harness::Codex, "gpt-b", Some(OTHER)).await;
        assert!(
            gateway
                .gather_handoff(&chat, &again)
                .await
                .unwrap()
                .is_none()
        );

        let gemini = gateway
            .gather_handoff(
                &chat,
                &target(Harness::Antigravity, "gemini-4-neon", None).await,
            )
            .await
            .unwrap()
            .unwrap();
        let mut member = member;
        member.native = "antigravity_x".into();
        let note = gateway
            .place_handoff(&member, gemini)
            .await
            .unwrap()
            .unwrap();
        assert!(note.contains("session context") && !note.contains("third answered"));
        let carried = store.carried_text("antigravity_x").await.unwrap().unwrap();
        assert!(carried.contains("before the first switch") && carried.contains("third answered"));
        responder.abort();
    }

    #[tokio::test]
    async fn a_codex_start_returns_its_claim_then_settles_on_the_native_turn() {
        let directory = tempfile::tempdir().unwrap();
        let gateway = crate::test_support::TestGateway::with_native_runtime(directory.path());
        let mut control = crate::test_support::FakeControl::attach(&gateway, 64)
            .await
            .requests;
        *gateway.control_init_result.lock().await = Some(json!({}));
        let starts = Arc::new(std::sync::Mutex::new(Vec::new()));
        let responder = {
            let gateway = gateway.clone();
            let starts = Arc::clone(&starts);
            tokio::spawn(async move {
                while let Some(raw) = control.recv().await {
                    let request: Value = serde_json::from_str(&raw).unwrap();
                    let result = match request["method"].as_str().unwrap() {
                        "thread/read" => {
                            json!({"thread":{"id":"thread-a","cwd":"/work","status":{"type":"idle"},"turns":[]}})
                        }
                        "thread/turns/list" | "thread/items/list" => {
                            json!({"data":[],"nextCursor":null})
                        }
                        "thread/resume" => json!({"thread":{"id":"thread-a","cwd":"/work"}}),
                        "thread/input/acceptance/read" => json!({"acceptance":null}),
                        "turn/start" => {
                            starts.lock().unwrap().push(request["params"].clone());
                            json!({"turn":{"id":"turn-9","status":"inProgress","items":[]}})
                        }
                        _ => json!({}),
                    };
                    if let Some(id) = request["id"].as_str()
                        && let Some(reply) = gateway.control_requests.lock().unwrap().remove(id)
                    {
                        let _ = reply.send(Ok(result));
                    }
                }
            })
        };
        let submission = gateway
            .submit_input("thread-a", "operator", test_request("thread-a", "input-1"))
            .await
            .unwrap();
        assert_eq!(submission.reply["disposition"], "claimed");
        let settled = tokio::time::timeout(Duration::from_secs(10), submission.settled())
            .await
            .unwrap();
        assert_eq!(
            (settled["disposition"].as_str(), settled["turnId"].as_str()),
            (Some("accepted"), Some("turn-9")),
            "{settled}"
        );
        let starts = starts.lock().unwrap().clone();
        assert_eq!(starts.len(), 1);
        assert_eq!(starts[0]["clientUserMessageId"], "input-1");
        assert!(
            starts[0].get("sandboxPolicy").is_none() && starts[0].get("approvalPolicy").is_none()
        );
        let read = gateway
            .chats
            .store
            .input("thread-a", "operator", "input-1")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(read.disposition, Disposition::Accepted);
        responder.abort();
    }

    #[test]
    fn only_voice_requests_carry_the_codex_voice_context() {
        let mut request = test_request("t", "i");
        assert!(!request.codex_context().contains_key(VOICE_CONTEXT));
        request.voice = true;
        assert_eq!(
            request.codex_context()[VOICE_CONTEXT]["value"],
            crate::providers::session_context::VOICE_CALL_AGENT_CONTEXT
        );
    }

    #[tokio::test]
    async fn read_only_claims_restore_only_the_access_they_narrowed() {
        let gateway = crate::test_support::TestGateway::new();
        let mut control = crate::test_support::FakeControl::attach(&gateway, 16)
            .await
            .requests;
        let writable =
            json!({"approvalPolicy":"on-request","sandboxPolicy":{"type":"workspaceWrite"}});
        let read_only = json!({"approvalPolicy":"never","sandboxPolicy":{"type":"readOnly"}});
        let narrowed = json!({"approvalPolicy":"untrusted","sandboxPolicy":{"type":"readOnly"}});
        let thread = Arc::new(std::sync::Mutex::new(writable.clone()));
        let responder = {
            let gateway = Arc::clone(&gateway);
            let thread = Arc::clone(&thread);
            tokio::spawn(async move {
                while let Some(raw) = control.recv().await {
                    let request: Value = serde_json::from_str(&raw).unwrap();
                    assert_eq!(request["method"], "thread/resume");
                    let access = thread.lock().unwrap().clone();
                    let result = json!({"approvalPolicy":access["approvalPolicy"],"sandbox":access["sandboxPolicy"]});
                    if let Some(id) = request["id"].as_str()
                        && let Some(reply) = gateway.control_requests.lock().unwrap().remove(id)
                    {
                        let _ = reply.send(Ok(result));
                    }
                }
            })
        };
        let member = Member {
            native: "thread-a".into(),
            chat: "thread-a".into(),
            harness: Harness::Codex,
            model_provider: None,
            state: crate::chats::MemberState::Resumable,
            coverage: 0,
        };
        let store = &gateway.chats.store;
        let access = |read| gateway.codex_access("thread-a", &member, read, None);
        let set = |policy: &Value| *thread.lock().unwrap() = policy.clone();

        let first = access(true).await.unwrap();
        assert_eq!(
            (first.policy.as_ref(), first.restores),
            (Some(&read_only), false)
        );
        set(&read_only);
        access(true).await.unwrap();
        assert_eq!(
            store.access_override("thread-a").await.unwrap(),
            Some(writable.clone())
        );
        let restored = access(false).await.unwrap();
        assert_eq!(
            (restored.policy, restored.restores),
            (Some(writable.clone()), true)
        );

        set(&narrowed);
        let manual = access(false).await.unwrap();
        assert_eq!((manual.policy, manual.restores), (None, false));
        assert_eq!(store.access_override("thread-a").await.unwrap(), None);
        access(true).await.unwrap();
        set(&read_only);
        assert_eq!(access(false).await.unwrap().policy, Some(narrowed));
        store.clear_access_override("thread-a").await.unwrap();

        access(true).await.unwrap();
        assert_eq!(store.access_override("thread-a").await.unwrap(), None);
        assert_eq!(access(false).await.unwrap().policy, None);
        responder.abort();
    }

    #[test]
    fn new_codex_members_reproduce_the_original_sandbox_or_refuse() {
        assert_eq!(
            sandbox_mode(&json!({"type":"workspaceWrite","networkAccess":false})),
            Ok("workspace-write")
        );
        assert_eq!(
            sandbox_mode(&json!({"type":"dangerFullAccess"})),
            Ok("danger-full-access")
        );
        assert!(sandbox_mode(&json!({"type":"externalSandbox"})).is_err());
    }
}
