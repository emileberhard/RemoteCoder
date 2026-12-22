use super::*;
use anyhow::Result;
use std::sync::atomic::Ordering;

use crate::providers::queued_messages::{
    Delivery, Queue, QueueAddError, QueueHold, QueuedMessage, QueuedOutcome, check_entry,
};

impl Antigravity {
    pub(crate) fn serves_queue(&self) -> bool {
        self.queue_served.load(Ordering::Acquire)
    }

    pub(crate) fn open_queue(&self) {
        self.queue_served.store(true, Ordering::Release);
    }

    pub(super) fn request_queue_drain(&self, thread: &str) {
        if self.queued_messages.has(thread) {
            self.queue_drains.request(thread);
        }
    }

    pub(crate) async fn queue_has_pending_work(&self, thread: &str) -> Result<bool> {
        let queue = self.queue_read(thread).await?;
        Ok(queue.hold.is_none() && !queue.entries.is_empty())
    }

    async fn queue_read(&self, thread: &str) -> Result<Queue> {
        let store = Arc::clone(&self.queued_messages);
        let thread = thread.to_owned();
        tokio::task::spawn_blocking(move || store.load(&thread)).await?
    }

    async fn queue_edit<T: Send + 'static>(
        &self,
        thread: &str,
        edit: impl FnOnce(&mut Queue) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let store = Arc::clone(&self.queued_messages);
        let id = thread.to_owned();
        let (result, changed) = tokio::task::spawn_blocking(move || {
            store.update(&id, |queue| {
                let previous = queue.clone();
                let result = edit(queue)?;
                Ok((result, !queue.lists_like(&previous)))
            })
        })
        .await??;
        if changed {
            self.emit(wire::notification(
                "thread/queue/changed",
                json!({"threadId":thread}),
            ))
            .await;
        }
        Ok(result)
    }

    fn queue_idle(&self, thread: &str) -> bool {
        !self
            .active
            .lock()
            .expect("Antigravity turns poisoned")
            .contains_key(thread)
            && self.store.restart_turn(thread).is_none()
    }

    async fn queue_paused(&self, thread: &str) -> Result<bool, RpcError> {
        Ok(self
            .snapshot(thread)
            .await?
            .turns
            .iter()
            .rev()
            .find(|turn| turn.kind == TurnKind::User)
            .is_some_and(|turn| turn.status == TurnStatus::Interrupted))
    }

    async fn start_queue_entry(
        self: &Arc<Self>,
        thread: &str,
        entry: &QueuedMessage,
        session_context: SessionContext,
    ) -> Result<String, RpcError> {
        let record = self.snapshot(thread).await?;
        let turn_id = if let Some(turn) = record
            .turns
            .iter()
            .find(|turn| turn.client_id.as_deref() == Some(&entry.id))
        {
            turn.id.clone()
        } else {
            let mut request = TurnRequest::from_params(&json!({
                "threadId":thread,"input":entry.input,"clientUserMessageId":entry.id,
            }))?;
            request.session_context = session_context;
            self.begin_turn(request, None, |_, _| {})
                .await
                .map_err(Refusal::into_error)?
                .id
        };
        let id = entry.id.clone();
        if let Err(error) = self
            .queue_edit(thread, move |queue| {
                queue.entries.retain(|entry| entry.id != id);
                queue.hold = None;
                Ok(())
            })
            .await
        {
            tracing::warn!(thread, %error, "A started Gemini message could not be removed from its queue");
        }
        Ok(turn_id)
    }

    async fn count_queue_failure(
        &self,
        thread: &str,
        entry: &QueuedMessage,
        error: &RpcError,
    ) -> Option<String> {
        let persistent = match error.code {
            RpcCode::InvalidParams => Some(
                "This Gemini conversation's folder or provider can't be used. Restore it or start a new conversation.",
            ),
            RpcCode::Unavailable => {
                Some("Gemini is unavailable. Check its sign-in or provider, then retry.")
            }
            _ => None,
        };
        let id = entry.id.clone();
        self.queue_edit(thread, move |queue| {
            let Some(head) = queue.entries.first_mut().filter(|head| head.id == id) else {
                return Ok(None);
            };
            head.failures = head.failures.saturating_add(1);
            let message = match persistent {
                Some(message) => message,
                None if head.failures >= 3 => "The queued Gemini message failed to start 3 times in a row. Retry, or check the gateway log.",
                None => return Ok(None),
            };
            head.failures = 0;
            queue.hold = Some(QueueHold { message: message.to_owned() });
            Ok(Some(message.to_owned()))
        }).await.unwrap_or_else(|error| {
            tracing::warn!(thread, %error, "A Gemini queued start failure could not be counted");
            None
        })
    }

    pub(crate) async fn recovery_pending(&self, thread: &str) -> Result<bool> {
        Ok(self.store.restart_turn(thread).is_some())
    }

    pub(crate) async fn recovery_carries(&self, thread: &str, id: &str) -> Result<bool> {
        let Some(turn) = self.store.restart_turn(thread) else {
            return Ok(false);
        };
        let record = self.snapshot(thread).await?;
        Ok(record
            .turns
            .iter()
            .any(|entry| entry.id == turn && entry.client_id.as_deref() == Some(id)))
    }

    pub(crate) async fn queue_add(
        &self,
        thread: &str,
        id: &str,
        input: Value,
    ) -> Result<QueuedMessage, QueueAddError> {
        let request = TurnRequest::from_params(&json!({"threadId":thread,"input":input}))
            .map_err(|error| QueueAddError::Invalid(error.message))?;
        if let Some(dictations) = &request.dictations {
            self.validate_dictations(Arc::clone(dictations))
                .await
                .map_err(|error| QueueAddError::Invalid(error.message))?;
        }
        check_entry(&input).map_err(|error| QueueAddError::Failed(error.into()))?;
        let _mutation = self.queue_mutation.lock().await;
        if !self.owns_thread(thread) {
            return Err(QueueAddError::Invalid(missing_thread(thread).message));
        }
        let record = self
            .snapshot(thread)
            .await
            .map_err(|error| QueueAddError::Failed(error.into()))?;
        if record
            .turns
            .iter()
            .any(|turn| turn.client_id.as_deref() == Some(id))
        {
            return Err(QueueAddError::Started);
        }
        let entry = QueuedMessage {
            id: id.to_owned(),
            input,
            delivery: Delivery::Queued,
            failures: 0,
        };
        let (result, added) = self
            .queue_edit(thread, move |queue| {
                if let Some(existing) = queue.entry(&entry.id) {
                    return Ok((existing.input == entry.input).then(|| (existing.clone(), false)));
                }
                queue.entries.push(entry.clone());
                Ok(Some((entry, true)))
            })
            .await
            .map_err(QueueAddError::Failed)?
            .ok_or(QueueAddError::Conflict)?;
        if added && let (Some(uploads), Some(dictations)) = (&self.uploads, request.dictations) {
            uploads
                .playback()
                .record(uploads, dictations.playback_binding(thread, id))
                .await;
        }
        self.request_queue_drain(thread);
        Ok(result)
    }

    pub(crate) async fn queued_messages(&self, thread: &str) -> Result<Queue> {
        self.queue_read(thread).await
    }

    pub(crate) async fn queue_delete(&self, thread: &str, id: &str) -> Result<bool> {
        let _mutation = self.queue_mutation.lock().await;
        let id = id.to_owned();
        let deleted = self
            .queue_edit(thread, move |queue| {
                let previous = queue.entries.len();
                queue.entries.retain(|entry| entry.id != id);
                if queue.entries.is_empty() {
                    queue.hold = None;
                }
                Ok(queue.entries.len() != previous)
            })
            .await?;
        self.request_queue_drain(thread);
        Ok(deleted)
    }

    pub(crate) async fn queue_ready(&self, thread: &str) -> Result<Option<QueuedMessage>> {
        if !self.queue_idle(thread) {
            return Ok(None);
        }
        let queue = self.queue_read(thread).await?;
        if queue.hold.is_some() || queue.entries.is_empty() || self.queue_paused(thread).await? {
            return Ok(None);
        }
        Ok(queue.entries.into_iter().next())
    }

    pub(crate) async fn queued_cwd(&self, thread: &str) -> Result<Option<String>> {
        let cwd = self.snapshot(thread).await?.cwd;
        Ok((!cwd.is_empty()).then_some(cwd))
    }

    pub(crate) async fn start_next_queued(
        self: &Arc<Self>,
        thread: &str,
        head: &QueuedMessage,
        session_context: SessionContext,
    ) -> QueuedOutcome {
        let _mutation = self.queue_mutation.lock().await;
        if self.closing.is_cancelled() {
            return QueuedOutcome::Waiting;
        }
        let current = match self.queue_ready(thread).await {
            Ok(Some(current)) if current.id == head.id => current,
            Ok(Some(_)) => return QueuedOutcome::Changed,
            Ok(None) => return QueuedOutcome::Waiting,
            Err(error) => {
                return QueuedOutcome::Failed {
                    error: error.into(),
                    held: None,
                };
            }
        };
        match self
            .start_queue_entry(thread, &current, session_context)
            .await
        {
            Ok(turn) => {
                self.queue_drains.deferrals().remove(thread);
                QueuedOutcome::Started(turn)
            }
            Err(error) if matches!(error.code, RpcCode::Conflict) => QueuedOutcome::Waiting,
            Err(error) => {
                let held = self.count_queue_failure(thread, &current, &error).await;
                QueuedOutcome::Failed { error, held }
            }
        }
    }

    pub(crate) async fn start_queued_now(
        self: &Arc<Self>,
        thread: &str,
        entry: &QueuedMessage,
        session_context: SessionContext,
    ) -> Result<String, RpcError> {
        let _mutation = self.queue_mutation.lock().await;
        if !self.queue_idle(thread) {
            return Err(RpcError::new(
                RpcCode::InvalidRequest,
                "thread already has an active or pending turn",
            ));
        }
        let queue = self.queue_read(thread).await?;
        let id = &entry.id;
        let entry = queue.entry(id).ok_or_else(|| {
            RpcError::new(
                RpcCode::InvalidRequest,
                format!("queued submission not found: {id}"),
            )
        })?;
        self.start_queue_entry(thread, entry, session_context).await
    }

    pub(crate) async fn queue_drain_requests(&self) -> Vec<String> {
        self.queue_drains.next().await
    }

    pub(crate) fn finish_queue_drain(&self, thread: &str) -> bool {
        self.queue_drains.finish(thread)
    }

    pub(crate) fn sweep_queue_drains(&self) {
        let threads = self.queued_messages.threads();
        self.queue_drains
            .deferrals()
            .retain(|thread, _| threads.contains(thread));
        for thread in threads {
            self.queue_drains.request(&thread);
        }
    }

    pub(crate) fn defer_queue(&self, thread: &str, reason: &str) -> bool {
        let mut deferrals = self.queue_drains.deferrals();
        if deferrals.get(thread).is_some_and(|last| last == reason) {
            return false;
        }
        deferrals.insert(thread.to_owned(), reason.to_owned());
        true
    }
}
