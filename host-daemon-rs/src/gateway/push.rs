use super::{AlertKind, ApnsSend, Gateway};
use crate::time::unix_seconds;
use serde_json::json;
use tokio::sync::mpsc;
use tracing::warn;

impl Gateway {
    pub(super) fn is_conversation_in_live_voice(&self, thread_id: &str) -> bool {
        self.voice
            .with_live_conversation(thread_id, |_| ())
            .is_some()
    }

    pub(super) fn received_completion_during_voice(&self, message: &serde_json::Value) -> bool {
        message["method"] == "turn/completed"
            && message
                .pointer("/params/threadId")
                .and_then(serde_json::Value::as_str)
                .is_some_and(|thread_id| self.is_conversation_in_live_voice(thread_id))
    }

    pub(super) async fn enqueue_completion_alert(&self, mut alert: ApnsSend, during_voice: bool) {
        if let Some(chat) = alert.payload["sessionID"]
            .as_str()
            .and_then(|thread| self.switched_chat(thread))
        {
            if let Some(thread) = alert.payload["sessionID"].as_str()
                && let Some(turn) = alert.payload["eventID"]
                    .as_str()
                    .and_then(|event| event.strip_prefix(thread))
                    .and_then(|rest| rest.strip_prefix(':'))
            {
                alert.payload["eventID"] = serde_json::json!(format!("{chat}:{turn}"));
            }
            alert.collapse_id = chat.clone();
            alert.payload["sessionID"] = serde_json::json!(chat);
        }
        if during_voice {
            alert.kind = AlertKind::TurnCompletionInVoice;
        }
        let tx = self.apns_completion_tx.lock().await.clone();
        if let Some(tx) = tx {
            let _ = tx.try_send(alert);
        }
    }

    pub(super) async fn apns_completion_loop(&self, mut rx: mpsc::Receiver<ApnsSend>) {
        while let Some(apns) = rx.recv().await {
            let thread_id = apns.payload["sessionID"].as_str();
            let event_id = apns.payload["eventID"].as_str();
            if apns.kind == AlertKind::TurnCompletionInVoice {
                self.record_user_alert_suppression(thread_id, "alert", event_id, "liveVoiceCall");
                continue;
            }
            if self.apns.check_alert_registration("alert").await.is_err() {
                continue;
            }
            if self
                .check_user_alert_ownership(thread_id, "alert", event_id)
                .await
                .is_err()
            {
                continue;
            }
            if apns.kind == AlertKind::TurnCompletion
                && self.is_conversation_muted(thread_id, event_id).await
            {
                self.record_user_alert_suppression(thread_id, "alert", event_id, "muted");
                continue;
            }
            self.apns
                .send_task_completion(
                    &apns.collapse_id,
                    &apns.title,
                    apns.subtitle.as_deref(),
                    &apns.body,
                    &apns.payload,
                )
                .await;
        }
    }

    /// Sends the `notify_user` alert through the same broker path as task
    /// completions. The error string is written for the model to read.
    pub(crate) async fn send_user_alert(
        &self,
        title: &str,
        body: &str,
        thread_id: Option<&str>,
    ) -> std::result::Result<(), String> {
        self.apns
            .check_alert_registration("userAlert")
            .await
            .map_err(|reason| format!("push notifications are unavailable ({reason})"))?;
        self.check_user_alert_ownership(thread_id, "userAlert", None)
            .await
            .map_err(|reason| match reason {
                "delegatedChild" => "Child notifications are suppressed; report through the parent conversation.".to_string(),
                _ => format!("Notification ownership could not be verified ({reason}); retry after the host notification service is available."),
            })?;
        self.apns
            .send_user_alert(title, body, thread_id)
            .await
            .map(|_| ())
            .map_err(|failure| failure.to_string())
    }

    /// One gate for every conversation-owned user alert, including questions,
    /// explicit notify_user calls and recovery failures. The authoritative
    /// Agents lookup is account-scoped and bounded to two seconds. Only its
    /// proven root result permits delivery; unavailable ancestry stays unknown.
    pub(super) async fn check_user_alert_ownership(
        &self,
        thread_id: Option<&str>,
        event: &str,
        event_id: Option<&str>,
    ) -> std::result::Result<(), &'static str> {
        let reason = match thread_id.filter(|id| !id.trim().is_empty()) {
            None => "missingThreadIdentity",
            Some(thread) => match self.is_agent_thread(thread).await {
                Ok(false) => return Ok(()),
                Ok(true) => "delegatedChild",
                Err(error) if error.is::<tokio::time::error::Elapsed>() => "ancestryTimeout",
                Err(_) => "ancestryUnavailable",
            },
        };
        self.record_user_alert_suppression(thread_id, event, event_id, reason);
        Err(reason)
    }

    async fn is_conversation_muted(&self, thread_id: Option<&str>, event_id: Option<&str>) -> bool {
        let Some(thread_id) = thread_id.filter(|id| !id.trim().is_empty()) else {
            return false;
        };
        match self
            .marks
            .is_muted(thread_id.to_owned(), unix_seconds() as i64)
            .await
        {
            Ok(muted) => muted,
            Err(error) => {
                warn!(
                    thread_id,
                    event_id, "conversation mute state unreadable; delivering: {error:#}"
                );
                false
            }
        }
    }

    pub(crate) fn record_user_alert_suppression(
        &self,
        thread_id: Option<&str>,
        event: &str,
        event_id: Option<&str>,
        reason: &str,
    ) {
        self.journal.push(
            event,
            json!({
                "outcome": "suppressed", "reason": reason,
                "sessionId": thread_id, "eventId": event_id,
                "accountID": Option::<&str>::None,
                "accountGeneration": Option::<u64>::None,
            }),
        );
    }
}
