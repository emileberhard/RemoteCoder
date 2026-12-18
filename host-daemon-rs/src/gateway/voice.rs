use super::{ClientTx, Gateway, UPSTREAM_SEND_TIMEOUT_SECONDS, claude_effort_wire_value};
use crate::observability::journal::Source;
use crate::observability::voice::VoiceLog;
use crate::rpc::error::{RpcCode, RpcData};
use crate::rpc::{RpcError, RpcResult};
use crate::time::unix_seconds;
use crate::voice::farewell::FarewellWatch;
use crate::voice::handoff::VoiceDelegations;
use crate::voice::session::VoiceExecutor;
use crate::voice::session::{
    AgentHangup, Hangup, StopRequest, VoiceCallEnded, VoiceSession, VoiceSessionOrigin,
    voice_mode_greeting, voice_mode_prompt,
};
use crate::wire::gateway::{
    EmptyResponse, RealtimeVoiceConnectedRequest, RealtimeVoiceListResponse,
    RealtimeVoiceStartRequest, RealtimeVoiceStartResponse, RealtimeVoiceStatusResponse,
};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tracing::{info, warn};

const DEFAULT_VOICE: &str = "arbor";

pub(super) struct Catalog(std::sync::Mutex<RealtimeVoiceListResponse>);

impl Default for Catalog {
    fn default() -> Self {
        Self(std::sync::Mutex::new(RealtimeVoiceListResponse {
            voices: vec![DEFAULT_VOICE.into()],
        }))
    }
}

impl Catalog {
    fn snapshot(&self) -> RealtimeVoiceListResponse {
        self.0.lock().expect("voice catalog poisoned").clone()
    }

    fn update(&self, value: Value) -> Result<()> {
        let catalog: RealtimeVoiceListResponse = serde_json::from_value(value)?;
        let mut ids = std::collections::HashSet::new();
        ensure!(
            catalog.voices.first().map(String::as_str) == Some(DEFAULT_VOICE)
                && catalog.voices.len() <= 128
                && catalog.voices.iter().all(|id| {
                    (1..=64).contains(&id.len())
                        && id.bytes().all(|b| {
                            b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-')
                        })
                        && ids.insert(id)
                }),
            "Invalid Live voice catalog"
        );
        *self.0.lock().expect("voice catalog poisoned") = catalog;
        Ok(())
    }

    pub(super) async fn run(
        self: Arc<Self>,
        router: Arc<crate::providers::router::Router>,
    ) -> Result<()> {
        let mut retry = Duration::from_secs(30);
        let interval = Duration::from_secs(300);
        loop {
            let delay = match router
                .live_voices()
                .await
                .and_then(|value| self.update(value))
            {
                Ok(()) => {
                    retry = Duration::from_secs(30);
                    interval
                }
                Err(error) => {
                    warn!(%error, "Live voice catalog refresh failed");
                    std::mem::replace(&mut retry, interval)
                }
            };
            tokio::time::sleep(delay).await;
        }
    }
}

impl Gateway {
    pub(super) async fn handle_voice_rpc(
        self: &Arc<Self>,
        client_id: u64,
        out_tx: &ClientTx,
        method: &str,
        obj: &serde_json::Map<String, Value>,
    ) -> Result<()> {
        let req_id = obj.get("id").cloned().unwrap_or(Value::Null);
        let params = obj.get("params").cloned().unwrap_or(Value::Null);
        let response =
            if crate::rpc::dispatch::routes_antigravity(method, obj) && !out_tx.antigravity {
                Err(RpcError::new(
                    RpcCode::Unavailable,
                    "Update RemoteCoder to open Antigravity conversations",
                ))
            } else {
                self.voice_rpc(client_id, method, params).await
            };
        self.respond(out_tx, req_id, response, None)
            .await
            .map(|_| ())
    }

    pub(super) async fn voice_rpc(
        self: &Arc<Self>,
        client_id: u64,
        method: &str,
        params: Value,
    ) -> RpcResult {
        match method {
            "voice/session/start" => {
                let request = serde_json::from_value::<RealtimeVoiceStartRequest>(params)
                    .map_err(anyhow::Error::from)
                    .and_then(RealtimeVoiceStartRequest::validate)
                    .map_err(|error| {
                        RpcError::new(
                            RpcCode::InvalidParams,
                            format!("invalid voice/session/start params: {error}"),
                        )
                    })?;
                let response = self
                    .start_voice_session(client_id, request, VoiceSessionOrigin::VoiceMode)
                    .await
                    .map_err(|error| {
                        if error.is::<VoiceCallEnded>() {
                            RpcError::new(RpcCode::CallEnded, error.to_string())
                                .with_data(RpcData::VoiceCallEnded)
                        } else {
                            error.into()
                        }
                    })?;
                Ok(serde_json::to_value(response).map_err(anyhow::Error::from)?)
            }
            "voice/session/connected" => {
                let request = serde_json::from_value::<RealtimeVoiceConnectedRequest>(params)
                    .map_err(|error| {
                        RpcError::new(
                            RpcCode::InvalidParams,
                            format!("invalid voice/session/connected params: {error}"),
                        )
                    })?;
                let response = self
                    .greet_voice_session(client_id, &request.realtime_session_id)
                    .await?;
                Ok(serde_json::to_value(response).map_err(anyhow::Error::from)?)
            }
            "voice/session/stop" => {
                let response = self.stop_voice_session(client_id).await?;
                Ok(serde_json::to_value(response).map_err(anyhow::Error::from)?)
            }
            "voice/session/status" => {
                let owner = self.voice.owner();
                Ok(serde_json::to_value(RealtimeVoiceStatusResponse {
                    active: owner.is_some(),
                    owned_by_current_client: owner
                        .as_ref()
                        .is_some_and(|owner| owner.client_id == client_id),
                })
                .map_err(anyhow::Error::from)?)
            }
            "voice/listVoices" => {
                Ok(serde_json::to_value(self.voice_catalog.snapshot())
                    .map_err(anyhow::Error::from)?)
            }
            _ => Err(RpcError::new(
                RpcCode::MethodNotFound,
                format!("unsupported voice method: {method}"),
            )),
        }
    }

    pub(super) async fn start_voice_session(
        self: &Arc<Self>,
        client_id: u64,
        request: RealtimeVoiceStartRequest,
        origin: VoiceSessionOrigin,
    ) -> Result<RealtimeVoiceStartResponse> {
        let transition = self.voice.transition().await;
        self.admit_voice_start(client_id, &request).await?;
        let RealtimeVoiceStartRequest {
            conversation_thread_id,
            realtime_session_id,
            replace_existing_session,
            cwd,
            mut model,
            effort,
            sdp,
            voice,
            mut initial_items,
        } = request;
        let executor = self.voice_executor(&conversation_thread_id)?;
        let mut effort = if executor != VoiceExecutor::Claude {
            effort
        } else {
            effort.as_deref().map(claude_effort_wire_value)
        };

        let admission = match origin {
            VoiceSessionOrigin::VoiceMode => self.voice.begin_start(
                &transition,
                client_id,
                &realtime_session_id,
                replace_existing_session,
            )?,
            VoiceSessionOrigin::SelfCall | VoiceSessionOrigin::Telephone => self
                .voice
                .begin_agent_call_start(&transition, client_id, &realtime_session_id)?,
        };
        if let Some(previous) = admission.preempted {
            info!(
                previous_client_id = previous.client_id,
                client_id,
                user_initiated = replace_existing_session,
                "realtime voice transport replaced"
            );
            if let Some(previous_tx) = self
                .clients
                .get(&previous.client_id)
                .map(|entry| entry.value().clone())
            {
                let _ = self.send_json_or_drop(
                    &previous_tx,
                    &serde_json::json!({
                        "method": "voice/session/preempted",
                        "params": {
                            "realtimeSessionId": previous.realtime_session_id,
                        }
                    }),
                );
            }
        }

        // A reconnect from the owning client replaces only its old realtime
        // transport. Any delegated agent turn keeps running in the normal chat.
        // The session was taken out before awaiting the stop so no lock is
        // held across the upstream round-trip.
        if let Some(previous) = admission.previous_session {
            previous.close_log("replaced");
        }
        if let Some(previous_thread_id) = admission.previous_realtime_thread_id {
            self.stop_live(&previous_thread_id).await?;
        }

        if let Some(predecessor_closed) = admission.predecessor_closed {
            tokio::time::timeout(
                Duration::from_secs_f64(UPSTREAM_SEND_TIMEOUT_SECONDS),
                predecessor_closed,
            )
            .await
            .context("previous voice transport did not close before startup timed out")?
            .context("voice start ended before the previous transport closed")?;
        }

        info!(
            provider = executor.provider_name(),
            model,
            voice = voice.as_deref().unwrap_or("default"),
            initial_item_count = initial_items.len(),
            "realtime voice session start requested"
        );
        if let Some(selection) = self.voice_chat_selection(&conversation_thread_id).await {
            (model, effort) = selection;
        } else if let Some(selection) = self
            .executor_settings(executor, &conversation_thread_id)
            .await?
        {
            (model, effort) = selection;
        }
        let instructions = match origin {
            VoiceSessionOrigin::VoiceMode => voice_mode_prompt(self.user_name.as_deref()),
            VoiceSessionOrigin::SelfCall | VoiceSessionOrigin::Telephone => {
                initial_items.pop().context("missing call brief")?.text
            }
        };
        let voice = voice.as_deref().unwrap_or(DEFAULT_VOICE);
        ensure!(
            self.clients.contains_key(&client_id),
            "voice client disconnected during session startup"
        );
        let live = self
            .create_live(&sdp, voice, &instructions, &initial_items)
            .await?;
        let realtime_thread_id = live.id.clone();
        let mut delegations = VoiceDelegations::new();
        if let Some(turn_id) = self
            .executor_active_turn(executor, &conversation_thread_id)
            .await
        {
            delegations.observe_turn(&turn_id, unix_seconds());
        }
        let session = VoiceSession {
            owner_client_id: client_id,
            realtime_session_id: realtime_session_id.clone(),
            realtime_thread_id: realtime_thread_id.clone(),
            conversation_thread_id,
            model: model.clone(),
            effort: effort.clone(),
            cwd,
            executor,
            delegations,
            tail_flush_dispatched: false,
            greeted: origin == VoiceSessionOrigin::VoiceMode && !replace_existing_session,
            farewell: (origin != VoiceSessionOrigin::Telephone)
                .then(|| FarewellWatch::for_user(self.user_name.as_deref())),
            started_at_unix_seconds: unix_seconds(),
            log: VoiceLog::open(&realtime_thread_id),
        };
        session.log_start(voice, initial_items.len());
        ensure!(
            self.clients.contains_key(&client_id) && self.voice.install(&transition, session),
            "voice client disconnected during session startup"
        );
        let answer = json!({"method":"thread/realtime/sdp","params":{"threadId":realtime_thread_id,"sdp":live.sdp}});
        let recovery = origin == VoiceSessionOrigin::VoiceMode && !replace_existing_session;
        if let Err(error) = self.launch_live(live, client_id, recovery).and_then(|_| {
            let tx = self
                .clients
                .get(&client_id)
                .map(|entry| entry.clone())
                .context("voice owner disconnected")?;
            self.send_json_or_drop(&tx, &answer)
        }) {
            self.clear_voice_session_or_drop(client_id, Some(&realtime_thread_id))
                .await;
            let _ = self.stop_live(&realtime_thread_id).await;
            return Err(error);
        }
        self.spawn_voice_watchdog(realtime_thread_id.clone());
        Ok(RealtimeVoiceStartResponse {
            realtime_thread_id,
            model,
            effort,
        })
    }

    pub(super) async fn read_codex_voice_settings(
        &self,
        thread_id: &str,
    ) -> Result<(String, Option<String>)> {
        let response = self
            .call_control(
                "thread/read",
                json!({ "threadId": thread_id, "includeTurns": false }),
            )
            .await?;
        let model = response["thread"]["model"]
            .as_str()
            .context("Codex returned no configured model for the voice conversation")?
            .to_string();
        let effort = response["thread"]["reasoningEffort"]
            .as_str()
            .map(str::to_string);
        Ok((model, effort))
    }

    pub(super) async fn greet_voice_session(
        &self,
        client_id: u64,
        realtime_session_id: &str,
    ) -> Result<EmptyResponse> {
        let greeting = self
            .voice
            .with_live_owned(client_id, realtime_session_id, |voice| {
                if voice.greeted {
                    return None;
                }
                voice.greeted = true;
                voice.log_event("session/greeting", serde_json::json!({}));
                Some(voice.realtime_thread_id.clone())
            })
            .context("voice session is no longer active")?;
        let Some(realtime_thread_id) = greeting else {
            return Ok(EmptyResponse {});
        };
        self.connect_live(
            &realtime_thread_id,
            voice_mode_greeting(self.user_name.as_deref()),
        )
        .await?;
        Ok(EmptyResponse {})
    }

    pub(super) async fn stop_voice_session(
        self: &Arc<Self>,
        client_id: u64,
    ) -> Result<EmptyResponse> {
        let transition = self.voice.transition().await;
        let (owner, realtime_thread_id) = match self.voice.begin_stop(&transition, client_id) {
            StopRequest::Ignored {
                owner_client_id: Some(owner_client_id),
            } => {
                info!(
                    client_id,
                    owner_client_id, "ignoring voice stop from a superseded transport"
                );
                return Ok(EmptyResponse {});
            }
            StopRequest::Ignored {
                owner_client_id: None,
            } => return Ok(EmptyResponse {}),
            StopRequest::Released {
                owner,
                realtime_thread_id,
            } => (owner, realtime_thread_id),
        };
        let recorded = self
            .record_call_transport_end(&owner, "media owner disconnected or stopped")
            .await;
        if let Ok(Some(record)) = &recorded {
            self.publish_call_state_or_drop(record);
        }
        let drained = self
            .stop_draining_voice_session(realtime_thread_id, "requested")
            .await;
        // Losing the durable receipt must never prevent media cleanup.
        drained?;
        recorded?;
        Ok(EmptyResponse {})
    }

    /// Ends the active call on the agent's behalf (the `end_voice_call` tool).
    ///
    /// The caller identity comes from the runtime, not the tool arguments.
    pub(crate) async fn end_voice_call_for_agent(
        self: &Arc<Self>,
        caller: &crate::agents::tools::Caller,
    ) -> bool {
        let Some(thread_id) = caller.thread_id.as_deref() else {
            return false;
        };
        // Serialize authorization and stopping with replacement: an old
        // call's authorized hang-up must never drain its successor.
        let transition = self.voice.transition().await;
        // Agent-initiated calls require the explicit call ID. A delayed no-arg
        // hangup from an earlier call on this same thread must not end its successor.
        if self.calls.active().await.is_some() {
            return false;
        }
        match self
            .voice
            .request_agent_hangup(&transition, thread_id, caller.provider)
        {
            Some(AgentHangup::Scheduled {
                realtime_thread_id,
                started,
            }) => self.spawn_farewell_close(realtime_thread_id, started),
            Some(AgentHangup::AlreadyScheduled) => true,
            Some(AgentHangup::Immediate(hangup)) => {
                self.finish_hangup(hangup, "agent tool").await;
                true
            }
            None => false,
        }
    }

    pub(super) fn check_voice_intent(
        self: &Arc<Self>,
        thread: String,
        text: String,
        check: tokio_util::sync::CancellationToken,
    ) {
        let Some(router) = self.inference_router.get().cloned() else {
            return;
        };
        let gateway = Arc::clone(self);
        self.voice_tasks.spawn("voice intent", async move {
            let start = tokio::time::Instant::now();
            let query = async {
                let question: Value =
                    serde_json::from_str(include_str!("../../prompts/voice-hang-up.json"))?;
                let answer = router
                    .decide(json!({
                        "model":crate::providers::router::JEV,
                        "state":{"latest":text},
                        "questions":{"next":question}
                    }))
                    .await?;
                answer
                    .pointer("/answers/next/probabilities/hang_up")
                    .and_then(Value::as_f64)
                    .filter(|score| (0.0..=1.0).contains(score))
                    .context("invalid voice intent probability")
            };
            let Some(result) = check
                .run_until_cancelled(tokio::time::timeout(Duration::from_secs(3), query))
                .await
            else {
                return Ok(());
            };
            let result = result.context("voice intent timeout").and_then(|v| v);
            let started = gateway
                .voice
                .with_live_realtime_thread(&thread, |session| {
                    if check.is_cancelled() {
                        return None;
                    }
                    session.log_event(
                        "farewell/decision",
                        json!({
                            "probability":result.as_ref().ok(),
                            "error":result.as_ref().err().map(ToString::to_string),
                            "elapsedMs":start.elapsed().as_millis()
                        }),
                    );
                    session.farewell.as_mut()?.decision(
                        &check,
                        *result.as_ref().ok()?,
                        tokio::time::Instant::now(),
                    )
                })
                .flatten();
            if let Some(started) = started {
                gateway.spawn_farewell_close(thread, started);
            }
            result.map(|_| ())
        });
    }

    pub(super) fn spawn_farewell_close(
        self: &Arc<Self>,
        realtime_thread_id: String,
        started: Arc<tokio::time::Instant>,
    ) -> bool {
        let gateway = Arc::clone(self);
        self.voice_tasks.spawn("voice farewell", async move {
            while let Some((close_at, _)) = gateway
                .voice
                .with_live_realtime_thread(&realtime_thread_id, |session| {
                    session.farewell.as_ref()?.close_at(&started)
                })
                .flatten()
            {
                tokio::time::sleep_until(
                    close_at
                        .min(tokio::time::Instant::now() + crate::voice::farewell::FAREWELL_QUIET),
                )
                .await;
                let transition = gateway.voice.transition().await;
                if let Some((hangup, reason)) =
                    gateway
                        .voice
                        .begin_farewell_hangup(&transition, &realtime_thread_id, &started)
                {
                    gateway.finish_hangup(hangup, reason).await;
                    break;
                }
            }
            Ok(())
        })
    }

    async fn finish_hangup(self: &Arc<Self>, hangup: Hangup, reason: &'static str) {
        if let Some(record) = self.active_call_for_owner(&hangup.owner).await {
            let ended = crate::voice::session::EndedCall {
                owner: hangup.owner,
                realtime_thread_id: Some(hangup.realtime_thread_id),
            };
            if let Err(error) = self
                .finish_agent_call(&record.call_id, reason, Some(ended))
                .await
            {
                warn!(%error, reason, "failed to finish in-app agent call");
            }
            return;
        }
        // Tombstone the call and tell every client it ended on purpose,
        // before GPT Live closes the realtime transport: the app must treat the
        // coming close as final instead of auto-reconnecting the call the
        // model just hung up. Broadcast-before-stop guarantees the client
        // sees `agentEnded` ahead of `thread/realtime/closed`.
        {
            let payload = serde_json::json!({
                "method": "voice/session/agentEnded",
                "params": {
                    "realtimeSessionId": hangup.owner.realtime_session_id,
                    "realtimeThreadId": hangup.realtime_thread_id,
                }
            });
            if let Err(error) = self.broadcast_json_or_drop(&payload, Source::Gateway) {
                warn!(%error, "failed to encode agent hangup notification");
            }
        }
        if let Err(error) = self
            .stop_draining_voice_session(Some(hangup.realtime_thread_id), reason)
            .await
        {
            warn!(%error, reason, "voice hang-up failed upstream");
        }
    }

    /// Asks GPT Live to stop the realtime call of a session that is already
    /// draining. Returns whether there was a session to drain.
    pub(super) async fn stop_draining_voice_session(
        self: &Arc<Self>,
        realtime_thread_id: Option<String>,
        reason: &'static str,
    ) -> Result<bool> {
        let Some(realtime_thread_id) = realtime_thread_id else {
            info!(
                reason,
                "realtime voice stop requested without an active session"
            );
            return Ok(false);
        };
        info!(
            realtime_thread_id,
            reason, "realtime voice session stop requested; draining for the transcript tail"
        );
        // The session stays alive in a draining state so the transcript
        // tail-flush handoff emitted by the stop can still reach the executor.
        let stop_result = self.stop_live(&realtime_thread_id).await;
        self.spawn_voice_finalize(realtime_thread_id);
        stop_result?;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::TestGateway;

    #[tokio::test]
    async fn voice_picker_reads_only_the_last_valid_catalog() {
        let gateway = TestGateway::new();
        let list = || gateway.voice_rpc(1, "voice/listVoices", json!({}));
        assert_eq!(list().await.unwrap(), json!({"voices":["arbor"]}));
        let valid = json!({"voices":["arbor","vale","avani"]});
        gateway.voice_catalog.update(valid.clone()).unwrap();
        for voices in [
            json!([]),
            json!(["vale", "arbor"]),
            json!(["arbor", ""]),
            json!(["arbor", "vale", "vale"]),
            json!(
                (0..129)
                    .map(|i| if i == 0 {
                        "arbor".to_owned()
                    } else {
                        format!("voice{i}")
                    })
                    .collect::<Vec<_>>()
            ),
        ] {
            assert!(
                gateway
                    .voice_catalog
                    .update(json!({"voices":voices}))
                    .is_err()
            );
            assert_eq!(list().await.unwrap(), valid);
        }
    }
}
