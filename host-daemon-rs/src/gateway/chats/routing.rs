use std::sync::Arc;

use serde_json::{Map, Value, json};

use super::submit::SubmitRequest;
use super::{invalid, single};
use crate::providers::claude::RunningTools;
use crate::agents::jobs::model::DeliveryState;
use crate::chats::{Disposition, Harness, IfActive, Member};
use crate::gateway::Gateway;
use crate::rpc::dispatch::{ChatScope, OwnedRequest, OwnedRoute, OwnedTarget, chat_scope};
use crate::rpc::{RpcError, RpcResult};

pub(super) const DELIVERY_PRODUCER: &str = "agent-delivery";

pub(in crate::gateway) enum ChatRoute {
    Unchanged,
    Refuse(RpcError),
    Owned(OwnedRequest),
}

fn addressed_thread(object: &Map<String, Value>) -> Option<&str> {
    let params = object.get("params")?;
    params
        .get("threadId")
        .or_else(|| params.get("conversationThreadId"))
        .and_then(Value::as_str)
}

fn mentioned_threads(object: &Map<String, Value>, scope: ChatScope) -> impl Iterator<Item = &str> {
    object
        .get("params")
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .filter(move |(key, _)| {
            matches!(
                key.as_str(),
                "threadId"
                    | "threadIds"
                    | "conversationThreadId"
                    | "agentThreadId"
                    | "ancestorThreadId"
                    | "parentThreadId"
                    | "realtimeThreadId"
                    | "sourceThreadId"
                    | "sourceThreadIds"
                    | "receiverThreadIds"
            ) || matches!(scope, ChatScope::Unsupported)
                && (key.ends_with("ThreadId") || key.ends_with("ThreadIds"))
        })
        .flat_map(|(_, value)| {
            value.as_str().into_iter().chain(
                value
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str),
            )
        })
}

fn required<'a>(params: &'a Value, field: &str) -> Result<&'a str, RpcError> {
    params
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| crate::chats::valid_id(value))
        .ok_or_else(|| invalid(format!("{field} is required")))
}

impl Gateway {
    pub(in crate::gateway) fn chat_route(
        &self,
        method: &str,
        object: &Map<String, Value>,
    ) -> ChatRoute {
        let scope = chat_scope(method);
        let Some((thread, chat)) =
            addressed_thread(object).and_then(|thread| Some((thread, self.switched_chat(thread)?)))
        else {
            return match mentioned_threads(object, scope)
                .find_map(|thread| self.switched_chat(thread))
            {
                Some(chat) if !matches!(scope, ChatScope::Resolving | ChatScope::Unscoped) => {
                    ChatRoute::Refuse(RpcError::upgrade_required(&chat, method))
                }
                _ => ChatRoute::Unchanged,
            };
        };
        let alias = chat != thread;
        match scope {
            ChatScope::Chat(lifetime) => ChatRoute::Owned(OwnedRequest {
                target: OwnedTarget::Gateway(OwnedRoute::Chats),
                lifetime,
            }),
            ChatScope::Resolving | ChatScope::Unscoped => ChatRoute::Unchanged,
            ChatScope::Public if !alias => ChatRoute::Unchanged,
            ChatScope::Origin if !alias && self.chats.store.bound_to_origin(&chat) => {
                ChatRoute::Unchanged
            }
            ChatScope::Public | ChatScope::Origin | ChatScope::Unsupported => {
                ChatRoute::Refuse(RpcError::upgrade_required(&chat, method))
            }
        }
    }

    pub(super) async fn switched_chat_rpc(
        self: &Arc<Self>,
        chat: &str,
        requested: &str,
        method: &str,
        params: Value,
    ) -> RpcResult {
        match method {
            "thread/read" | "thread/resume" | "thread/turns/list" | "thread/items/list" => {
                self.chat_history_rpc(chat, method, &params).await
            }
            "thread/fork" => self.fork_chat(chat, params).await,
            "thread/queue/add"
            | "thread/queue/list"
            | "thread/queue/delete"
            | "thread/queue/start" => self.chat_queue_rpc(chat, method, &params).await,
            "turn/interrupt" => {
                let turn = required(&params, "turnId")?;
                let member = self.exact_member(chat, requested, turn).await?;
                self.hold_chat_queue(chat, "Stopped").await;
                self.interrupt_member(&member, turn).await
            }
            "turn/steer" => {
                let turn = required(&params, "expectedTurnId")?.to_owned();
                let member = self.exact_member(chat, requested, &turn).await?;
                let mut params = params;
                params["threadId"] = json!(member.native);
                self.steer_member(&member, &turn, &params).await
            }
            "turn/inspect" => {
                let turn = required(&params, "turnId")?;
                let member = self.exact_member(chat, requested, turn).await?;
                let mut native = params.clone();
                native["threadId"] = json!(member.native);
                let mut inspection = self.inspect_execution(native).await?;
                if inspection.get("threadId").is_some() {
                    inspection["threadId"] = json!(requested);
                }
                inspection["rcMember"] =
                    json!({"threadId":member.native,"provider":member.harness});
                Ok(inspection)
            }
            _ => Err(RpcError::upgrade_required(chat, method)),
        }
    }

    async fn exact_member(
        &self,
        chat: &str,
        requested: &str,
        turn: &str,
    ) -> Result<Member, RpcError> {
        let members = self.chat_members(chat).await.map_err(RpcError::from)?;
        let native = if requested != chat {
            requested.to_owned()
        } else {
            match single(
                self.chats
                    .store
                    .turn(chat, turn)
                    .await
                    .map_err(RpcError::from)?,
                chat,
                turn,
            )? {
                Some(row) => row.member,
                None => self
                    .running_member(&members, chat, turn)
                    .await
                    .unwrap_or_else(|| chat.to_owned()),
            }
        };
        members
            .into_iter()
            .find(|member| member.native == native)
            .ok_or_else(|| super::missing_turn(chat, turn))
    }

    async fn running_member(&self, members: &[Member], chat: &str, turn: &str) -> Option<String> {
        for member in members.iter().filter(|member| member.native != chat) {
            if matches!(self.member_activity(member).await, super::Activity::Running(running) if running == turn)
            {
                return Some(member.native.clone());
            }
        }
        None
    }

    async fn interrupt_member(&self, member: &Member, turn: &str) -> RpcResult {
        match member.harness {
            Harness::Codex => {
                self.interrupt_codex_turn(json!({"threadId":member.native,"turnId":turn}))
                    .await
            }
            Harness::Claude => self
                .stop_claude_turn(&member.native, turn)
                .await
                .map(|()| json!({})),
            Harness::Antigravity => {
                let provider = self.antigravity().ok_or_else(|| {
                    RpcError::new(
                        crate::rpc::error::RpcCode::Unavailable,
                        "Gemini is unavailable",
                    )
                })?;
                provider.interrupt(&member.native, turn).await?;
                self.stop_waits(&member.native).await;
                Ok(json!({}))
            }
        }
    }

    async fn steer_member(&self, member: &Member, turn: &str, params: &Value) -> RpcResult {
        match member.harness {
            Harness::Codex => self
                .call_control("turn/steer", params.clone())
                .await
                .map_err(RpcError::from),
            Harness::Claude => {
                self.claude_turn_steer(params, RunningTools::MoveToBackground)
                    .await
            }
            Harness::Antigravity => {
                let provider = self.antigravity().ok_or_else(|| {
                    RpcError::new(
                        crate::rpc::error::RpcCode::Unavailable,
                        "Gemini is unavailable",
                    )
                })?;
                let request = crate::providers::antigravity::TurnRequest::from_params(params)?;
                provider.steer(turn, request).await?;
                Ok(json!({"turnId": turn}))
            }
        }
    }

    pub(in crate::gateway) async fn deliver_chat_input(
        self: &Arc<Self>,
        chat: &str,
        delivery_id: &str,
        text: &str,
    ) -> RpcResult {
        let input = json!([{"type":"text","text":text}]);
        let request = SubmitRequest::new(chat, delivery_id, input.clone(), IfActive::Steer);
        let reply = self
            .submit_input(chat, DELIVERY_PRODUCER, request)
            .await?
            .settled()
            .await;
        if reply["disposition"] == "wait" {
            let queued = self
                .chat_queue_rpc(
                    chat,
                    "thread/queue/add",
                    &json!({"clientUserMessageId": delivery_id, "input": input}),
                )
                .await?;
            let state = DeliveryState::Submitted {
                route: "conversationQueue".into(),
            };
            return Ok(
                json!({"deliveryId":delivery_id,"deliveryState":state,"conversationInput":reply,"queued":queued}),
            );
        }
        let reason = reply["reason"].as_str().unwrap_or_default().to_owned();
        let state = match reply["disposition"]
            .as_str()
            .and_then(|value| Disposition::parse(value).ok())
        {
            Some(Disposition::Accepted | Disposition::Recovering | Disposition::Delivered) => {
                DeliveryState::Accepted {
                    receipt: reply.to_string(),
                }
            }
            Some(Disposition::Claimed | Disposition::Sending | Disposition::Unknown) => {
                DeliveryState::Uncertain { reason }
            }
            _ => DeliveryState::Blocked {
                reason: if reason.is_empty() {
                    "the conversation did not accept the delivery".into()
                } else {
                    reason
                },
            },
        };
        Ok(json!({"deliveryId":delivery_id,"deliveryState":state,"conversationInput":reply}))
    }
}
