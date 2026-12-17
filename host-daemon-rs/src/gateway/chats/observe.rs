use std::collections::HashSet;
use std::sync::Arc;

use serde::Deserialize;
use serde_json::{Value, json};

use super::invalid;
use crate::chats::Harness;
use crate::gateway::transport::ClientFrame;
use crate::gateway::{ClientTx, Gateway};
use crate::notifications::history::NotificationOrigin;
use crate::notifications::notification_thread_id;
use crate::rpc::error::{RpcCode, RpcData};
use crate::rpc::{RpcError, RpcResult};
use crate::time::unix_seconds;

const MAX_SUBSCRIPTIONS: usize = 64;

const SECONDARY_DROPPED: &[&str] = &[
    "thread/started",
    "thread/name/updated",
    "thread/closed",
    "thread/archived",
    "thread/unarchived",
    "thread/deleted",
    "thread/settings/updated",
    "thread/status/changed",
    "thread/compacted",
];

const ORIGIN_DROPPED: &[&str] = &["thread/settings/updated", "thread/status/changed"];

pub(in crate::gateway) enum ChatView {
    Native,
    Drop,
    Chat(Vec<Value>),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Cursor {
    thread_id: String,
    epoch: String,
    after_sequence: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ChatSubscriptions {
    thread_ids: Vec<String>,
    #[serde(default)]
    cursors: Vec<Cursor>,
}

impl Gateway {
    pub(in crate::gateway) async fn chat_view(&self, message: &Value) -> ChatView {
        if message.get("id").is_some() {
            return ChatView::Native;
        }
        let Some(thread) = notification_thread_id(message) else {
            return ChatView::Native;
        };
        if message["method"] == "thread/deleted"
            && self.switched_chat(&thread).is_none()
            && let Err(error) = self.chats.store.forget(&thread).await
        {
            tracing::warn!(%error, %thread, "a deleted conversation kept its chat records");
        }
        let Some(chat) = self.switched_chat(&thread) else {
            return ChatView::Native;
        };
        let method = message["method"].as_str().unwrap_or_default();
        let secondary = thread != chat;
        let dropped = if secondary {
            SECONDARY_DROPPED
        } else {
            ORIGIN_DROPPED
        };
        if dropped.contains(&method) {
            return ChatView::Drop;
        }
        let mut view = message.clone();
        if let Some(params) = view["params"].as_object_mut() {
            params.remove("startedAtOrdinal");
        }
        if secondary && view["params"].get("threadId").is_some() {
            view["params"]["threadId"] = json!(chat);
        }
        let mut views = Vec::with_capacity(2);
        if let ("turn/started" | "turn/completed", Some(turn)) = (
            method,
            view["params"]["turn"]["id"].as_str().map(str::to_owned),
        ) {
            let started = method == "turn/started";
            if let Some(marker) = self
                .observe_chat_turn(&chat, &thread, &turn, started, &view["params"]["turn"])
                .await
            {
                view["params"]["turn"]["rcSwitch"] = marker;
            }
            views.push(view);
            let status = if started {
                json!({"type":"active","activeFlags":[]})
            } else {
                json!({"type":"idle"})
            };
            views.push(json!({"method":"thread/status/changed","params":{"threadId":chat,"status":status}}));
        } else {
            views.push(view);
        }
        ChatView::Chat(views)
    }

    async fn observe_chat_turn(
        &self,
        chat: &str,
        member: &str,
        turn: &str,
        started: bool,
        value: &Value,
    ) -> Option<Value> {
        let store = &self.chats.store;
        let now = unix_seconds() as i64;
        if started {
            let started_at = value["startedAt"].as_i64().unwrap_or(now);
            if let Ok(indexed) = store
                .index_turn(chat, member, turn, Some("inProgress"), Some(started_at))
                .await
            {
                let _ = store.advance_coverage(member, indexed).await;
            }
            let pending = self
                .chats
                .markers
                .lock()
                .expect("chat markers poisoned")
                .get(member)
                .cloned();
            if let Some(marker) = pending
                && let Some(revision) = marker["revision"].as_u64()
            {
                let _ = store
                    .mark_switch(chat, member, turn, revision, marker)
                    .await;
            }
        } else {
            let status = value["status"].as_str().unwrap_or("completed");
            let _ = store.set_turn_status(member, turn, status, Some(now)).await;
            self.request_chat_drain(chat);
        }
        store
            .turn(chat, turn)
            .await
            .ok()?
            .into_iter()
            .find(|row| row.member == member)?
            .switch
    }

    pub(in crate::gateway) async fn record_chat_views(
        self: &Arc<Self>,
        message: &Value,
        views: Vec<Value>,
        origin: NotificationOrigin,
    ) -> Option<u64> {
        let mut first = None;
        for (index, mut view) in views.into_iter().enumerate() {
            let frame = match ClientFrame::prepare(&mut view, self.tool_media.as_ref()).await {
                Ok(frame) => frame,
                Err(error) => {
                    tracing::warn!(%error, "failed to encode conversation notification");
                    continue;
                }
            };
            let sequence = if index == 0 {
                let during_voice = self.received_completion_during_voice(&view);
                self.record_agent_notification_for_clients(
                    frame.text(),
                    message,
                    &view,
                    origin,
                    during_voice,
                )
                .await
            } else {
                match frame.text() {
                    Some(raw) => Some(
                        self.record_notification_history(
                            raw,
                            notification_thread_id(&view),
                            origin,
                        )
                        .await,
                    ),
                    None => None,
                }
            };
            if let Some(record) = sequence
                && !record.is_new
            {
                return Some(record.sequence);
            }
            let sequence = sequence.map(|record| record.sequence);
            first = first.or(sequence);
            match frame.stamp(&view, sequence) {
                Ok(frame) => self.broadcast_claude_content(&frame, &view),
                Err(error) => {
                    tracing::warn!(%error, "failed to annotate conversation notification")
                }
            }
        }
        first
    }

    pub(in crate::gateway) fn control_observes(&self, thread: &str) -> bool {
        let Some(generation) = self.control.current() else {
            return false;
        };
        generation
            .observed_chats
            .lock()
            .expect("chat observation poisoned")
            .contains(thread)
    }

    pub(in crate::gateway) async fn observe_chat_members(&self, chat: &str) {
        let Ok(members) = self.chats.store.members(chat).await else {
            return;
        };
        for member in members {
            if member.harness == Harness::Codex {
                self.observe_codex_member(&member.native).await;
            }
        }
    }

    pub(in crate::gateway) async fn observe_codex_member(&self, thread: &str) {
        if self.control_observes(thread) {
            return;
        }
        let Some(generation) = self.control.current() else {
            return;
        };
        match self
            .call_control(
                "thread/resume",
                json!({"threadId":thread,"excludeTurns":true}),
            )
            .await
        {
            Ok(_) => {
                generation
                    .observed_chats
                    .lock()
                    .expect("chat observation poisoned")
                    .insert(thread.to_owned());
            }
            Err(error) => {
                tracing::warn!(thread, error = %format!("{error:#}"), "switched conversation member is not observed");
            }
        }
    }

    pub(in crate::gateway) async fn set_chat_subscriptions(
        &self,
        client: &ClientTx,
        params: Value,
    ) -> RpcResult {
        let request: ChatSubscriptions = serde_json::from_value(params)
            .map_err(|_| invalid("threadIds and cursors are required"))?;
        if request.thread_ids.len() > MAX_SUBSCRIPTIONS {
            return Err(RpcError::new(
                RpcCode::Capacity,
                format!("At most {MAX_SUBSCRIPTIONS} conversations may be subscribed"),
            )
            .with_data(RpcData::SubscriptionCapacity {
                limit: MAX_SUBSCRIPTIONS,
            }));
        }
        let mut chats = Vec::with_capacity(request.thread_ids.len());
        let mut threads = HashSet::with_capacity(request.thread_ids.len());
        for thread in &request.thread_ids {
            if !crate::chats::valid_id(thread) {
                return Err(invalid(
                    "threadIds must contain conversation IDs of at most 512 bytes",
                ));
            }
            let chat = self.switched_chat(thread).unwrap_or_else(|| thread.clone());
            if !threads.insert(chat.clone()) {
                return Err(invalid("threadIds must name distinct conversations"));
            }
            chats.push(chat);
        }
        for cursor in &request.cursors {
            let chat = self
                .switched_chat(&cursor.thread_id)
                .unwrap_or_else(|| cursor.thread_id.clone());
            if !threads.contains(&chat) {
                return Err(invalid("every cursor must name a subscribed conversation"));
            }
        }
        client.content_subscriptions.replace_threads(threads);
        for chat in &chats {
            if self.switched_chat(chat).is_some() {
                self.observe_chat_members(chat).await;
            }
        }
        let core = self.core.lock().await;
        let history = &core.notification_history;
        let epoch = history.epoch().to_owned();
        let watermark = history.latest_sequence();
        let subscriptions = chats
            .iter()
            .map(|chat| {
                let resync = request
                    .cursors
                    .iter()
                    .find(|cursor| {
                        self.switched_chat(&cursor.thread_id)
                            .unwrap_or_else(|| cursor.thread_id.clone())
                            == *chat
                    })
                    .is_some_and(|cursor| {
                        history.cursor_needs_resync(&cursor.epoch, cursor.after_sequence)
                    });
                json!({"threadId":chat,"epoch":epoch,"watermark":watermark,"resyncRequired":resync})
            })
            .collect::<Vec<_>>();
        Ok(json!({"subscriptions": subscriptions}))
    }
}
