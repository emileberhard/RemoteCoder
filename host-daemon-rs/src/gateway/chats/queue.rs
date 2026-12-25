use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use serde_json::{Value, json};

use tokio::sync::OwnedMutexGuard;

use super::submit::{Retry, Submission, SubmitRequest};
use crate::chats::{Disposition, IfActive};
use crate::gateway::Gateway;
use crate::gateway::thread_queue::{
    id_conflict, queue_error, queue_page, started_turn, submission,
};
use crate::providers::queued_messages::{
    MAX_START_FAILURES, Queue, QueueDrains, QueueHold, QueuedMessage, QueuedMessages, check_entry,
};
use crate::rpc::error::RpcCode;
use crate::rpc::{RpcError, RpcResult};

const PRODUCER: &str = "queue";
const SWEEP_INTERVAL: Duration = Duration::from_secs(30);

pub(super) struct ChatQueue {
    messages: Option<Arc<QueuedMessages>>,
    drains: QueueDrains,
}

impl ChatQueue {
    pub(super) fn new(state: Option<&Path>) -> Self {
        Self {
            messages: state
                .map(|state| Arc::new(QueuedMessages::open(state.join("chats").join("queue")))),
            drains: QueueDrains::default(),
        }
    }

    fn messages(&self) -> Result<Arc<QueuedMessages>, RpcError> {
        self.messages
            .clone()
            .ok_or_else(RpcError::queue_unsupported)
    }
}

fn required<'a>(params: &'a Value, field: &str) -> Result<&'a str, RpcError> {
    params
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| crate::chats::valid_id(value))
        .ok_or_else(|| RpcError::new(RpcCode::InvalidParams, format!("{field} is required")))
}

impl Gateway {
    pub(in crate::gateway) async fn native_queue_guard(
        &self,
        thread: &str,
        method: &str,
    ) -> Result<OwnedMutexGuard<()>, RpcError> {
        let guard = self.chats.lock(thread).await;
        if let Some(chat) = self.switched_chat(thread) {
            return Err(RpcError::upgrade_required(&chat, method));
        }
        Ok(guard)
    }

    pub(super) fn request_chat_drain(&self, chat: &str) {
        self.chats.queue.drains.request(chat);
    }

    pub(super) fn start_chat_queue(self: &Arc<Self>) {
        let Ok(messages) = self.chats.queue.messages() else {
            return;
        };
        for chat in messages.threads() {
            self.request_chat_drain(&chat);
        }
        let gateway = Arc::clone(self);
        self.command_tasks.spawn("chat queue drain", async move {
            loop {
                let chats = gateway.chats.queue.drains.next().await;
                for chat in chats {
                    loop {
                        gateway.drain_chat_queue(&chat).await;
                        if !gateway.chats.queue.drains.finish(&chat) {
                            break;
                        }
                    }
                }
            }
        });
        let gateway = Arc::clone(self);
        self.command_tasks.spawn("chat queue sweep", async move {
            let mut interval = tokio::time::interval(SWEEP_INTERVAL);
            interval.tick().await;
            loop {
                interval.tick().await;
                for chat in messages.threads() {
                    gateway.request_chat_drain(&chat);
                }
            }
        });
    }

    async fn chat_queue(&self, chat: &str) -> Result<Queue, RpcError> {
        self.chats
            .queue
            .messages()?
            .read(chat)
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, format!("{error:#}")))
    }

    async fn update_chat_queue<T: Send + 'static>(
        &self,
        chat: &str,
        operation: impl FnOnce(&mut Queue) -> Result<T> + Send + 'static,
    ) -> Result<T, RpcError> {
        let edit = self
            .chats
            .queue
            .messages()?
            .edit(chat, operation)
            .await
            .map_err(|error| queue_error(chat, error))?;
        if edit.listing_changed {
            self.publish_chat_queue_changed(chat);
        }
        Ok(edit.result)
    }

    pub(super) fn publish_chat_queue_changed(&self, chat: &str) {
        let message = json!({"method":"thread/queue/changed","params":{"threadId":chat}});
        self.jobs.notify_provider_event(&message);
        match crate::gateway::transport::ClientFrame::encode(&message) {
            Ok(frame) => self.broadcast_claude_content(&frame, &message),
            Err(error) => tracing::warn!(%error, "failed to encode conversation queue change"),
        }
    }

    pub(super) async fn hold_chat_queue(&self, chat: &str, message: &str) {
        let _guard = self.chats.lock(chat).await;
        let message = message.to_owned();
        let _ = self
            .update_chat_queue(chat, move |queue| {
                if !queue.entries.is_empty() {
                    queue.hold = Some(QueueHold { message });
                }
                Ok(())
            })
            .await;
    }

    pub(super) async fn chat_queue_rpc(
        self: &Arc<Self>,
        chat: &str,
        method: &str,
        params: &Value,
    ) -> RpcResult {
        match method {
            "thread/queue/add" => {
                let _guard = self.chats.lock(chat).await;
                let id = required(params, "clientUserMessageId")?.to_owned();
                let input = params
                    .get("input")
                    .filter(|input| input.as_array().is_some_and(|input| !input.is_empty()))
                    .cloned()
                    .ok_or_else(|| RpcError::new(RpcCode::InvalidParams, "input is required"))?;
                check_entry(&input)?;
                if let Some(existing) = self
                    .chats
                    .store
                    .input(chat, PRODUCER, &id)
                    .await
                    .map_err(RpcError::from)?
                    && existing.disposition != Disposition::NotStarted
                {
                    return Err(RpcError::new(
                        RpcCode::InvalidRequest,
                        "This message has already started",
                    ));
                }
                let added = self
                    .update_chat_queue(chat, move |queue| Ok(queue.add(id, input)))
                    .await?
                    .ok_or_else(id_conflict)?;
                self.request_chat_drain(chat);
                Ok(json!({"queuedSubmission": submission(&added.message)}))
            }
            "thread/queue/list" => {
                let queue = self.chat_queue(chat).await?;
                let mut response = queue_page(&queue, params)?;
                if queue.hold.is_none() && self.chats.store.input_hold(chat).await?.is_some() {
                    response["hold"] = json!({"message":super::submit::HOLD_MESSAGE});
                }
                Ok(response)
            }
            "thread/queue/delete" => {
                let id = required(params, "queuedSubmissionId")?.to_owned();
                let _guard = self.chats.lock(chat).await;
                if let Some(record) = self.chats.store.input(chat, PRODUCER, &id).await?
                    && matches!(
                        record.disposition,
                        Disposition::Claimed
                            | Disposition::Sending
                            | Disposition::Accepted
                            | Disposition::Recovering
                            | Disposition::Delivered
                            | Disposition::Unknown
                    )
                {
                    return Err(RpcError::new(
                        RpcCode::Conflict,
                        "This message has already been claimed",
                    ));
                }
                let deleted = self
                    .update_chat_queue(chat, move |queue| Ok(queue.remove(&id)))
                    .await?;
                Ok(json!({"deleted": deleted}))
            }
            "thread/queue/start" => {
                let guard = self.chats.lock(chat).await;
                let requested = params
                    .get("queuedSubmissionId")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                let entry = self
                    .update_chat_queue(chat, move |queue| {
                        let index = match &requested {
                            Some(id) => queue.entries.iter().position(|entry| &entry.id == id),
                            None => (!queue.entries.is_empty()).then_some(0),
                        };
                        let Some(index) = index else {
                            return Ok(None);
                        };
                        let entry = queue.entries.remove(index);
                        queue.entries.insert(0, entry.clone());
                        queue.hold = None;
                        Ok(Some(entry))
                    })
                    .await?
                    .ok_or_else(|| {
                        RpcError::new(RpcCode::InvalidParams, "No queued message to start")
                    })?;
                let reply = self
                    .submit_queued(chat, &entry, guard, Retry::StartNow)
                    .await?
                    .settled()
                    .await;
                self.settle_queued(chat, &entry.id, &reply).await;
                match (reply["disposition"].as_str(), reply["turnId"].as_str()) {
                    (Some("wait"), _) => Err(RpcError::new(
                        RpcCode::InvalidRequest,
                        reply["message"]
                            .as_str()
                            .unwrap_or("thread already has an active or pending turn"),
                    )),
                    (_, Some(turn)) => Ok(started_turn(turn)),
                    _ => Err(RpcError::new(
                        RpcCode::InvalidRequest,
                        reply["message"]
                            .as_str()
                            .unwrap_or("The queued message did not start."),
                    )),
                }
            }
            _ => Err(RpcError::queue_unsupported()),
        }
    }

    async fn submit_queued(
        self: &Arc<Self>,
        chat: &str,
        entry: &QueuedMessage,
        guard: OwnedMutexGuard<()>,
        retry: Retry,
    ) -> Result<Submission, RpcError> {
        let mut request = SubmitRequest::new(chat, &entry.id, entry.input.clone(), IfActive::Queue);
        if let Some(previous) = self
            .chats
            .store
            .input(chat, PRODUCER, &entry.id)
            .await
            .map_err(RpcError::from)?
            && previous.disposition == Disposition::NotStarted
        {
            request.retry_attempt = Some(previous.attempt);
        }
        self.submit_locked(chat, PRODUCER, request, guard, retry)
            .await
    }

    async fn settle_queued(&self, chat: &str, id: &str, reply: &Value) {
        let disposition = reply["disposition"]
            .as_str()
            .and_then(|value| Disposition::parse(value).ok());
        match disposition {
            None | Some(Disposition::Wait | Disposition::Claimed) => {}
            Some(Disposition::NotStarted) if reply["reason"] == super::submit::BACKGROUND_WORK => {}
            Some(Disposition::NotStarted) if reply["retryable"] == true => {
                let id = id.to_owned();
                let message = reply["message"]
                    .as_str()
                    .unwrap_or("The queued message did not start.")
                    .to_owned();
                let _ = self
                    .update_chat_queue(chat, move |queue| {
                        let Some(entry) = queue.entries.iter_mut().find(|entry| entry.id == id)
                        else {
                            return Ok(());
                        };
                        entry.failures = entry.failures.saturating_add(1);
                        if entry.failures >= MAX_START_FAILURES {
                            queue.hold = Some(QueueHold { message });
                        }
                        Ok(())
                    })
                    .await;
            }
            Some(
                Disposition::Sending
                | Disposition::Unknown
                | Disposition::Accepted
                | Disposition::Recovering
                | Disposition::Delivered,
            ) => {
                let id = id.to_owned();
                let _ = self
                    .update_chat_queue(chat, move |queue| {
                        queue.remove(&id);
                        Ok(())
                    })
                    .await;
            }
            Some(_) => {
                let message = reply["message"]
                    .as_str()
                    .unwrap_or("The queued message did not start.")
                    .to_owned();
                let _ = self
                    .update_chat_queue(chat, move |queue| {
                        queue.hold = Some(QueueHold { message });
                        Ok(())
                    })
                    .await;
            }
        }
    }

    async fn drain_chat_queue(self: &Arc<Self>, chat: &str) {
        if self.is_draining() {
            return;
        }
        let guard = self.chats.lock(chat).await;
        let Ok(queue) = self.chat_queue(chat).await else {
            return;
        };
        if queue.hold.is_some() || !matches!(self.chats.store.input_hold(chat).await, Ok(None)) {
            return;
        }
        let Some(head) = queue.entries.first().cloned() else {
            return;
        };
        match self
            .submit_queued(chat, &head, guard, Retry::TransientOnly)
            .await
        {
            Ok(submission) => {
                let reply = submission.settled().await;
                self.settle_queued(chat, &head.id, &reply).await;
            }
            Err(error) => {
                let message = format!("The next message did not start: {}", error.message);
                let _ = self
                    .update_chat_queue(chat, move |queue| {
                        queue.hold = Some(QueueHold { message });
                        Ok(())
                    })
                    .await;
            }
        }
    }
}
