use super::transport::ClientFrame;
use super::{ClientTx, Gateway};
use crate::notifications::history::{NotificationOrigin, Recorded, ReplayRequest};
use crate::notifications::{notification_thread_id, should_store_notification_method};
use crate::storage::tool_media::ToolMediaStore;
use crate::time::unix_seconds;
use crate::wire::tool_media::may_carry_tool_media;
use anyhow::Result;
use serde_json::Value;
use std::sync::Arc;
use tracing::warn;

impl Gateway {
    /// Records an agent notification for replay and push side effects.
    ///
    /// Shared by the Codex control reader and the Claude translator so both
    /// providers get identical replay history, APNs, and Live Activity behavior.
    pub(super) async fn record_agent_notification(
        self: &Arc<Self>,
        raw: &str,
        origin: NotificationOrigin,
    ) -> Option<u64> {
        let parsed = serde_json::from_str::<Value>(raw).ok()?;
        self.record_agent_notification_value(raw, &parsed, origin)
            .await
    }

    pub(super) async fn record_agent_notification_value(
        self: &Arc<Self>,
        raw: &str,
        message: &Value,
        origin: NotificationOrigin,
    ) -> Option<u64> {
        if matches!(origin, NotificationOrigin::Observer { .. })
            && let Some(thread) = notification_thread_id(message)
            && self.control_observes(&thread)
        {
            return None;
        }
        match Box::pin(self.chat_view(message)).await {
            super::chats::ChatView::Native => {}
            super::chats::ChatView::Drop => {
                self.jobs.notify_provider_event(message);
                return None;
            }
            super::chats::ChatView::Chat(views) => {
                return Box::pin(self.record_chat_views(message, views, origin)).await;
            }
        }
        let during_voice = self.received_completion_during_voice(message);
        let compacted =
            match compact_notification(self, raw, message, self.tool_media.as_ref()).await {
                Ok(compacted) => compacted,
                Err(error) => {
                    warn!(%error, "failed to encode notification for replay");
                    return None;
                }
            };
        let history_raw = compacted
            .as_ref()
            .map_or(Some(raw), |(frame, _)| frame.text());
        self.record_agent_notification_for_clients(
            history_raw,
            message,
            message,
            origin,
            during_voice,
        )
        .await
        .map(|record| record.sequence)
    }

    pub(super) async fn record_agent_notification_for_clients(
        self: &Arc<Self>,
        raw: Option<&str>,
        message: &Value,
        view: &Value,
        origin: NotificationOrigin,
        during_voice: bool,
    ) -> Option<Recorded> {
        // Server requests are not notifications. Keeping them out of history
        // also preserves their byte-identical forwarding contract.
        if message.get("id").is_some() {
            return None;
        }
        let method = message.get("method").and_then(Value::as_str)?;
        self.jobs.notify_provider_event(message);
        if !should_store_notification_method(method) {
            return None;
        }
        self.questions.ingest(message).await;
        let thread_id = notification_thread_id(message);
        let recorded = match raw {
            Some(raw) => {
                self.record_notification_history(raw, notification_thread_id(view), origin)
                    .await
            }
            None => self
                .core
                .lock()
                .await
                .notification_history
                .record_unretained(),
        };
        if recorded.is_new
            && matches!(
                origin,
                NotificationOrigin::Client { .. }
                    | NotificationOrigin::Control { .. }
                    | NotificationOrigin::Observer { .. }
            )
            && matches!(
                method,
                "item/started" | "item/completed" | "turn/started" | "turn/completed"
            )
        {
            self.forward_voice_agent_notification(message).await;
        }
        if recorded.is_new && method == "thread/started" {
            self.turn_edits.observe_header(&message["params"]["thread"]);
        }
        if recorded.is_new {
            self.note_edit_event(message);
        }
        self.review.ingest(view, recorded.is_new);
        if recorded.is_new && method == "thread/name/updated" {
            self.invalidate_live_activity_title(thread_id.as_deref());
            self.refresh_live_activity().await;
        }
        if recorded.is_new
            && let Some(thread_id) = thread_id
        {
            self.record_thread_lifecycle(method, &thread_id).await;
        }

        if let Some((_method, _key, apns, live_activity)) =
            self.capture_agent_message(message).await
        {
            if let Some(apns) = apns
                && !self.is_planned_interruption(method, message)
            {
                self.enqueue_completion_alert(apns, during_voice).await;
            }
            if let Some(live_activity) = live_activity {
                self.publish_live_activity(live_activity).await;
            }
        }
        Some(recorded)
    }

    pub(super) async fn prepare_forwarded_notification(
        self: &Arc<Self>,
        raw: &str,
        message: &Value,
        origin: NotificationOrigin,
    ) -> Result<Option<ClientFrame>> {
        if message.get("id").is_none()
            && let Some(thread) = notification_thread_id(message)
            && let Some(chat) = self.switched_chat(&thread)
        {
            if !self.control_observes(&thread) {
                if message["method"] == "turn/started" {
                    let gateway = Arc::clone(self);
                    self.command_tasks
                        .spawn("observe switched conversation", async move {
                            gateway.observe_chat_members(&chat).await;
                            Ok(())
                        });
                }
                self.record_agent_notification_value(raw, message, origin)
                    .await;
            }
            return Ok(None);
        }
        let during_voice = self.received_completion_during_voice(message);
        let compacted = compact_notification(self, raw, message, self.tool_media.as_ref()).await?;
        let (frame, client_message) = match compacted {
            Some((frame, compacted)) => (frame, Some(compacted)),
            None => (ClientFrame::from_raw(raw), None),
        };
        let sequence = self
            .record_agent_notification_for_clients(
                frame.text(),
                message,
                message,
                origin,
                during_voice,
            )
            .await
            .map(|record| record.sequence);
        frame
            .stamp(client_message.as_ref().unwrap_or(message), sequence)
            .map(Some)
    }

    /// Feeds a provider-generated notification into the same funnel as Codex
    /// Codex traffic: replay history, push side effects, then client fanout.
    pub(crate) async fn ingest_agent_notification(self: &Arc<Self>, mut message: Value) {
        let during_voice = self.received_completion_during_voice(&message);
        self.forward_voice_agent_notification(&message).await;
        match Box::pin(self.chat_view(&message)).await {
            super::chats::ChatView::Native => {}
            super::chats::ChatView::Drop => {
                self.jobs.notify_provider_event(&message);
                return;
            }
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
                warn!(%error, "failed to encode provider notification");
                return;
            }
        };
        let sequence = self
            .record_agent_notification_for_clients(
                frame.text(),
                &message,
                &message,
                NotificationOrigin::Provider,
                during_voice,
            )
            .await
            .map(|record| record.sequence);
        match frame.stamp(&message, sequence) {
            Ok(frame) => self.broadcast_claude_content(&frame, &message),
            Err(error) => warn!(%error, "failed to annotate provider notification"),
        }
    }

    pub(super) async fn notification_floor(&self) -> u64 {
        self.core
            .lock()
            .await
            .notification_history
            .latest_sequence()
    }

    pub(super) async fn notification_position(&self) -> (String, u64) {
        let core = self.core.lock().await;
        (
            core.notification_history.epoch().to_owned(),
            core.notification_history.latest_sequence(),
        )
    }

    #[cfg(test)]
    pub(super) async fn push_notification_history(
        &self,
        raw: &str,
        thread_id: Option<String>,
        origin: NotificationOrigin,
    ) -> u64 {
        self.record_notification_history(raw, thread_id, origin)
            .await
            .sequence
    }

    pub(super) async fn record_notification_history(
        &self,
        raw: &str,
        thread_id: Option<String>,
        origin: NotificationOrigin,
    ) -> Recorded {
        self.core
            .lock()
            .await
            .notification_history
            .record(raw, thread_id, origin, unix_seconds())
    }

    pub(super) async fn handle_daemon_replay_notifications(
        &self,
        out_tx: &ClientTx,
        req_id: Option<Value>,
        params: Option<Value>,
    ) -> Result<()> {
        let request = ReplayRequest::from_params(params.as_ref())
            .including_antigravity(out_tx.antigravity)
            .subscribed_to(out_tx.content_subscriptions.threads());
        let page = self
            .core
            .lock()
            .await
            .notification_history
            .replay(&request, unix_seconds());
        let mut result = page.into_wire(unix_seconds());
        if !out_tx.antigravity_routes
            && let Some(entries) = result["notifications"].as_array_mut()
        {
            for entry in entries {
                super::antigravity::legacy_notification(&mut entry["message"]);
            }
        }
        let msg = serde_json::json!({
            "id": req_id.unwrap_or(Value::Null),
            "result": result,
        });
        self.send_json_awaiting_capacity(out_tx, &msg).await
    }
}

pub(super) async fn compact_notification(
    gateway: &Gateway,
    raw: &str,
    message: &Value,
    media: Option<&ToolMediaStore>,
) -> Result<Option<(ClientFrame, Value)>> {
    if !may_carry_tool_media(raw) && !raw.contains("userMessage") {
        return Ok(None);
    }
    let mut compacted = message.clone();
    if gateway.project_notification(&mut compacted).await {
        return Ok(Some((
            ClientFrame::prepare(&mut compacted, media).await?,
            compacted,
        )));
    }
    Ok(ClientFrame::compact(&mut compacted, media)
        .await?
        .map(|frame| (frame, compacted)))
}
