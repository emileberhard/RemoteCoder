use super::Gateway;
use crate::providers::ConversationProvider;
use crate::providers::antigravity::TurnRequest;
use crate::providers::claude::{ClaudeUserInput, TurnControlError, session_uuid_from_thread_id};
use crate::rpc::RpcError;
use crate::rpc::error::RpcCode;
use crate::voice::session::{VoiceExecutor, VoiceSession};
use anyhow::Context;
use serde_json::json;
use std::sync::Arc;

pub(super) struct VoiceInput {
    pub(super) text: String,
    pub(super) client_id: String,
    pub(super) is_tail: bool,
}

impl Gateway {
    pub(super) fn voice_executor(&self, thread: &str) -> Result<VoiceExecutor, RpcError> {
        if self.switched_chat(thread).is_some() {
            return Ok(VoiceExecutor::Native);
        }
        match ConversationProvider::for_thread(thread) {
            ConversationProvider::Codex => Ok(VoiceExecutor::Native),
            ConversationProvider::Claude if self.claude_settings.enabled => {
                Ok(VoiceExecutor::Claude)
            }
            ConversationProvider::Claude => Err(RpcError::new(
                RpcCode::Internal,
                "Claude provider is disabled on this host",
            )),
            ConversationProvider::Antigravity if self.antigravity().is_some() => {
                Ok(VoiceExecutor::Antigravity)
            }
            ConversationProvider::Antigravity => Err(RpcError::new(
                RpcCode::Unavailable,
                "Gemini provider is disabled on this host",
            )),
        }
    }

    pub(super) async fn executor_settings(
        &self,
        executor: VoiceExecutor,
        thread: &str,
    ) -> Result<Option<(String, Option<String>)>, RpcError> {
        match executor {
            VoiceExecutor::Claude => match self.claude_agent() {
                Some(agent) => agent
                    .runtime_settings_for_command(thread)
                    .await
                    .map(|selection| selection.map(|selection| (selection.model, selection.effort)))
                    .map_err(|error| RpcError::new(RpcCode::Internal, error)),
                None => Ok(None),
            },
            VoiceExecutor::Antigravity => Ok(Some(
                self.job_antigravity()?.recorded_selection(thread).await?,
            )),
            VoiceExecutor::Native => Ok(Some(self.read_codex_voice_settings(thread).await?)),
        }
    }

    pub(super) async fn executor_exists(&self, executor: VoiceExecutor, thread: &str) -> bool {
        if self.switched_chat(thread).is_some() {
            return true;
        }
        match executor {
            VoiceExecutor::Claude => match self.claude_agent() {
                Some(agent) => agent.has_runtime(thread).await,
                None => false,
            },
            VoiceExecutor::Antigravity => self
                .antigravity()
                .is_some_and(|provider| provider.owns_thread(thread)),
            VoiceExecutor::Native => self.control.current().is_some(),
        }
    }

    pub(super) async fn executor_active_turn(
        &self,
        executor: VoiceExecutor,
        thread: &str,
    ) -> Option<String> {
        if let Some(chat) = self.switched_chat(thread) {
            return self.chat_running_turn(&chat).await;
        }
        match executor {
            VoiceExecutor::Claude => self.claude_agent()?.active_turn_id(thread).await,
            VoiceExecutor::Antigravity => self.antigravity()?.active_turn_id(thread),
            VoiceExecutor::Native => self.observed_codex_turn(thread).await,
        }
    }

    pub(super) async fn executor_submit(
        self: &Arc<Self>,
        executor: VoiceExecutor,
        session: &VoiceSession,
        input: &VoiceInput,
        inherited_turn: Option<String>,
    ) -> Result<(String, bool), RpcError> {
        if let Some(chat) = self.switched_chat(&session.conversation_thread_id) {
            let submitted = self.chat_voice_submit(&chat, input).await?;
            self.device_tools
                .record_turn_driver(session.owner_client_id, &chat, &submitted.0);
            return Ok(submitted);
        }
        match executor {
            VoiceExecutor::Claude => {
                self.claude_voice_submit(session, input, inherited_turn)
                    .await
            }
            VoiceExecutor::Antigravity => {
                let provider = self.job_antigravity()?;
                let thread = &session.conversation_thread_id;
                let params = json!({"threadId":thread,"clientUserMessageId":input.client_id,
                    "input":[{"type":"text","text":input.text}],"model":session.model,"effort":session.effort});
                if let Some(turn) = inherited_turn.or_else(|| provider.active_turn_id(thread)) {
                    match provider
                        .steer(&turn, TurnRequest::from_params(&params)?)
                        .await
                    {
                        Ok(_) => return Ok((turn, true)),
                        Err(error) if error.kind() == Some("turnNotRunning") => {}
                        Err(error) => return Err(error),
                    }
                }
                let mut request = TurnRequest::from_params(&params)?;
                request.session_context = self.antigravity_turn_context(thread).await;
                let accepted = provider
                    .start_turn(request, |thread, turn| {
                        self.device_tools
                            .record_turn_driver(session.owner_client_id, thread, turn);
                    })
                    .await?;
                let turn = accepted["turn"]["id"].as_str().ok_or_else(|| {
                    RpcError::new(
                        RpcCode::Internal,
                        "Gemini accepted voice input without a turn id",
                    )
                })?;
                Ok((turn.to_owned(), false))
            }
            VoiceExecutor::Native => {
                let thread = &session.conversation_thread_id;
                if input.is_tail {
                    return self.inject_voice_tail(thread, input).await;
                }
                let mut params = json!({"threadId":thread,"clientUserMessageId":input.client_id,
                    "input":[{"type":"text","text":input.text}],
                    "additionalContext":{"remote_coder_voice":{"kind":"application","value":include_str!("../../prompts/voice-call-agent.md")}}
                });
                let expected = match inherited_turn {
                    Some(id) => Some(id),
                    None => {
                        let snapshot = self
                            .call_control(
                                "thread/read",
                                json!({"threadId":thread,"includeTurns":false}),
                            )
                            .await?;
                        match snapshot
                            .pointer("/thread/status/type")
                            .and_then(|v| v.as_str())
                        {
                            Some("idle") => None,
                            Some("active") => Some(
                                self.current_codex_turn(thread)
                                    .await?
                                    .context("No exact active Codex turn for voice")?,
                            ),
                            _ => {
                                return Err(RpcError::new(
                                    RpcCode::Unavailable,
                                    "Codex voice conversation unavailable",
                                ));
                            }
                        }
                    }
                };
                let (turn, steered) = if let Some(id) = expected {
                    params["expectedTurnId"] = json!(id);
                    let response = self.call_control("turn/steer", params).await?;
                    if response["turnId"] != id {
                        return Err(RpcError::new(
                            RpcCode::Internal,
                            "Unexpected Codex steer receipt",
                        ));
                    }
                    (id, true)
                } else {
                    let response = self.job_start_codex_input(params).await?;
                    (
                        response["turn"]["id"]
                            .as_str()
                            .context("Missing Codex turn ID")?
                            .to_owned(),
                        false,
                    )
                };
                self.device_tools
                    .record_turn_driver(session.owner_client_id, thread, &turn);
                Ok((turn, steered))
            }
        }
    }

    async fn inject_voice_tail(
        &self,
        thread: &str,
        input: &VoiceInput,
    ) -> Result<(String, bool), RpcError> {
        self.call_control("thread/inject_items",json!({"threadId":thread,"items":[{"type":"message","role":"user","content":[{"type":"input_text","text":input.text}]}]})).await?;
        Ok((input.client_id.clone(), false))
    }

    async fn chat_voice_submit(
        self: &Arc<Self>,
        chat: &str,
        input: &VoiceInput,
    ) -> Result<(String, bool), RpcError> {
        if input.is_tail
            && let Some(member) = self.chat_tail_member(chat).await?
            && member.harness == crate::chats::Harness::Codex
        {
            return self.inject_voice_tail(&member.native, input).await;
        }
        let mut request = super::chats::SubmitRequest::new(
            chat,
            &input.client_id,
            json!([{"type":"text","text":input.text}]),
            crate::chats::IfActive::Steer,
        );
        request.voice = true;
        let reply = self
            .submit_input(chat, "voice", request)
            .await?
            .settled()
            .await;
        match (reply["disposition"].as_str(), reply["turnId"].as_str()) {
            (Some("accepted" | "recovering"), Some(turn)) => Ok((turn.to_owned(), false)),
            (Some("delivered"), Some(turn)) => Ok((turn.to_owned(), true)),
            (disposition, _) => Err(RpcError::new(
                RpcCode::Unavailable,
                format!(
                    "the conversation did not take the voice request ({})",
                    reply["reason"]
                        .as_str()
                        .or(disposition)
                        .unwrap_or("unknown")
                ),
            )),
        }
    }

    async fn claude_voice_submit(
        &self,
        session: &VoiceSession,
        input: &VoiceInput,
        inherited_turn: Option<String>,
    ) -> Result<(String, bool), RpcError> {
        let session_uuid = session_uuid_from_thread_id(&session.conversation_thread_id)
            .ok_or_else(|| RpcError::new(RpcCode::InvalidParams, "Invalid Claude thread id"))?;
        let mut delegation = if input.is_tail {
            ClaudeUserInput::transcript_tail(input.text.clone())
        } else {
            ClaudeUserInput::text(input.text.clone())
        };
        delegation.client_id = Some(input.client_id.clone());
        let first_turn = self
            .claude_history
            .session_path(session_uuid.to_string())
            .await
            .is_err();
        let agent = self
            .claude_agent()
            .ok_or_else(|| RpcError::new(RpcCode::Internal, "Claude agent is not running"))?;

        let active_turn_id = match inherited_turn {
            Some(turn_id) => Some(turn_id),
            None => agent.active_turn_id(&session.conversation_thread_id).await,
        };
        let steered = active_turn_id.is_some();
        let turn_request = crate::providers::claude::ClaudeTurnRequest {
            claude_account: None,
            thread_id: session.conversation_thread_id.clone(),
            session_uuid: session_uuid.to_string(),
            first_turn,
            input: delegation.clone(),
            selection: crate::providers::claude::ClaudeSelection {
                model: session.model.clone(),
                effort: session.effort.clone(),
                fast: agent
                    .fast_mode(&session.conversation_thread_id, &session.model)
                    .await,
            },
            cwd: session.cwd.clone(),
        };
        let started_turn = if let Some(active_turn_id) = active_turn_id {
            match agent
                .steer(
                    &session.conversation_thread_id,
                    &active_turn_id,
                    &delegation,
                    crate::providers::claude::RunningTools::MoveToBackground,
                )
                .await
            {
                Ok(()) => Ok(active_turn_id),
                // The inherited turn finished between binding and steering.
                // The utterance must still reach the executor.
                Err(TurnControlError::NotRunning { .. }) => {
                    agent.start_turn_with_recorded_selection(turn_request).await
                }
                Err(TurnControlError::Failed(err)) => Err(err),
            }
        } else {
            agent.start_turn_with_recorded_selection(turn_request).await
        };
        started_turn
            .map(|turn| (turn, steered))
            .map_err(RpcError::from)
    }
}
