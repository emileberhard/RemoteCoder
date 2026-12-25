use std::sync::Arc;

use anyhow::{Context, Result};
use axum::http::{HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::post;
use axum::{Json, Router};
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tokio_util::task::AbortOnDropHandle;

use super::Gateway;
use super::live_commands::CommandRequest;
use crate::agents::jobs::model::ToolScope;
use crate::agents::tools::Caller;
use crate::http::live_commands;
use crate::http::server::auth::bearer_token;
use crate::providers::ConversationProvider;
use crate::runtime::rpc::RpcClient;
use crate::storage::visual_preview::{self, Attempt, Commands, SavedState, Script};
use crate::storage::visuals::Published;
use crate::turns::TurnKey;

impl Gateway {
    pub(crate) fn visual_conversation(&self, caller: &Caller) -> Option<String> {
        let thread = caller.thread_id.as_ref()?;
        Some(self.switched_chat(thread).unwrap_or_else(|| thread.clone()))
    }

    pub(crate) async fn saved_visual_state(&self, caller: &Caller, title: &str) -> SavedState {
        let Some(conversation) = self.visual_conversation(caller) else {
            return SavedState::Unavailable {};
        };
        match self.read_visual_state(&conversation, title).await {
            Ok(state) => SavedState::Known { json: state.json },
            Err(_) => SavedState::Unavailable {},
        }
    }

    pub(crate) async fn try_visual(
        self: &Arc<Self>,
        caller: &Caller,
        published: &Published,
        source: &str,
        directory: Result<String, String>,
        attempt: &mut Attempt,
    ) -> Result<(), String> {
        let state = self.saved_visual_state(caller, &published.title).await;
        let (commands, _server) = match directory {
            Ok(directory) => {
                let (commands, server) = self
                    .serve_commands(directory)
                    .await
                    .map_err(|error| format!("{error:#}"))?;
                (commands, Some(server))
            }
            Err(reason) => (Commands::Refused { reason }, None),
        };
        visual_preview::attempt(published, state, Script { source, commands }, attempt)
            .await
            .map_err(|error| error.to_string())
    }

    pub(super) fn end_turn_tools(&self, turn: &TurnKey) {
        self.device_tools
            .turn_ended(turn.thread_id(), turn.turn_id());
        let _ = self.ended_turns.send(turn.clone());
    }

    pub(crate) fn visual_cancelled(
        &self,
        caller: &Caller,
    ) -> impl Future<Output = &'static str> + use<> {
        let mut draining = self.draining.subscribe();
        let mut endings = self.ended_turns.subscribe();
        let turn = caller
            .thread_id
            .as_deref()
            .zip(caller.turn_id.as_deref())
            .map(|(thread, turn)| TurnKey::new(thread, turn));
        let ended = turn
            .as_ref()
            .is_some_and(|turn| self.device_tools.has_ended(turn));
        async move {
            if ended {
                return "The publishing turn stopped.";
            }
            loop {
                tokio::select! {
                    _ = draining.wait_for(|draining| *draining) => return "The host is restarting. Publish again once it is back.",
                    result = endings.recv() => match result {
                        Ok(other) if Some(&other) != turn.as_ref() => continue,
                        Ok(_) => return "The publishing turn stopped.",
                        Err(_) => return "The publishing turn could not be confirmed.",
                    }
                }
            }
        }
    }

    pub(crate) async fn visual_command_directory(&self, caller: &Caller) -> Result<String, String> {
        let thread = caller
            .thread_id
            .as_deref()
            .ok_or("the calling conversation is unknown")?;
        if caller.turn_id.is_none() {
            return Err("the calling turn is unknown".into());
        }
        let unconfirmed =
            |error: anyhow::Error| format!("this conversation's access is unconfirmed: {error:#}");
        let identity = self.agent_conversation(thread).map_err(unconfirmed)?;
        let scope = self
            .jobs
            .agent_for_conversation(&identity)
            .await
            .map_err(unconfirmed)?
            .and_then(|agent| agent.tool_scope);
        if matches!(scope, Some(ToolScope::ReadOnly { .. }))
            || self
                .read_only_turn_root(thread)
                .await
                .map_err(unconfirmed)?
                .is_some()
        {
            return Err("this conversation is read-only".into());
        }
        if caller.provider == ConversationProvider::Codex
            && !self
                .codex_has_full_access(thread)
                .await
                .map_err(unconfirmed)?
        {
            return Err("this conversation does not have full access".into());
        }
        self.conversation_directory(thread)
            .await
            .map_err(|error| error.message)
    }

    async fn codex_has_full_access(&self, thread: &str) -> Result<bool> {
        let mut codex = RpcClient::connect(&self.codex).await?;
        let resumed: Value = codex
            .request(
                "thread/resume",
                json!({"threadId": thread, "excludeTurns": true}),
            )
            .await?;
        Ok(
            resumed["approvalPolicy"] == "never"
                && resumed["sandbox"]["type"] == "dangerFullAccess",
        )
    }

    async fn serve_commands(
        self: &Arc<Self>,
        directory: String,
    ) -> Result<(Commands, AbortOnDropHandle<()>)> {
        let token = format!("{:016x}{:016x}", getrandom::u64()?, getrandom::u64()?);
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .context("could not open a command port for the try")?;
        let url = format!("http://{}/commands/live", listener.local_addr()?);
        let gateway = Arc::clone(self);
        let expected = token.clone();
        let app = Router::new().route(
            "/commands/live",
            post(
                move |headers: HeaderMap, Json(request): Json<CommandRequest>| async move {
                    if bearer_token(&headers) != Some(expected.as_str()) {
                        return StatusCode::UNAUTHORIZED.into_response();
                    }
                    live_commands::respond(&gateway, request, std::future::pending()).await
                },
            ),
        );
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        Ok((
            Commands::Server {
                url,
                token,
                directory,
            },
            AbortOnDropHandle::new(server),
        ))
    }
}

#[cfg(test)]
mod tests {
    use futures_util::FutureExt;

    use super::*;
    use crate::test_support::TestGateway;

    #[tokio::test]
    async fn a_try_ends_with_its_own_turn_even_when_that_turn_already_ended() {
        let gateway = TestGateway::new();
        let turn_end = |turn: &str| {
            gateway.visual_cancelled(&Caller {
                provider: ConversationProvider::Codex,
                thread_id: Some("thread".into()),
                turn_id: Some(turn.into()),
            })
        };
        let during = turn_end("turn");
        let next = turn_end("next");
        gateway.end_turn_tools(&TurnKey::new("thread", "turn"));
        assert!(during.now_or_never().is_some());
        assert!(turn_end("turn").now_or_never().is_some());
        assert!(next.now_or_never().is_none());
    }
}
