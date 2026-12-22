use super::Gateway;
use crate::providers::ConversationProvider;
use crate::rpc::error::{RpcCode, RpcData};
use crate::rpc::{RpcError, RpcResult};
use crate::tasks::owned_tasks::OwnedTasks;
use anyhow::{Context, Result};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;
use tokio::sync::{OwnedSemaphorePermit, Semaphore, oneshot};

const MAX_RENAME_THREADS: usize = 1_024;
const MAX_RENAME_NAME_BYTES: usize = 4_096;
const CALLER_WAIT: Duration = Duration::from_secs(30);

#[derive(Default)]
pub(super) struct Renames {
    threads: Mutex<HashMap<String, Weak<RenameState>>>,
    tasks: OwnedTasks,
}

struct RenameState {
    generation: AtomicU64,
    serial: Arc<tokio::sync::Mutex<()>>,
    capacity: Arc<Semaphore>,
}

pub(super) struct Candidate {
    state: Arc<RenameState>,
    generation: u64,
}

#[derive(Debug)]
pub(super) enum RenameFailure {
    Definite(RpcError),
    Unknown(RpcError),
}

impl RenameFailure {
    pub(super) fn into_error(self) -> RpcError {
        match self {
            Self::Definite(error) | Self::Unknown(error) => error,
        }
    }
}

enum Rename {
    Manual,
    Automatic {
        generation: u64,
        previous: String,
        requested: bool,
    },
}

impl Renames {
    fn state(&self, thread: &str) -> std::result::Result<Arc<RenameState>, RpcError> {
        if thread.is_empty() || thread.len() > 512 {
            return Err(RpcError::new(RpcCode::InvalidParams, "Invalid threadId"));
        }
        let mut threads = self.threads.lock().expect("rename registry poisoned");
        threads.retain(|_, state| state.strong_count() > 0);
        if let Some(state) = threads.get(thread).and_then(Weak::upgrade) {
            return Ok(state);
        }
        if threads.len() >= MAX_RENAME_THREADS {
            return Err(RpcError::capacity());
        }
        let state = Arc::new(RenameState {
            generation: AtomicU64::new(0),
            serial: Arc::new(tokio::sync::Mutex::new(())),
            capacity: Arc::new(Semaphore::new(2)),
        });
        threads.insert(thread.to_owned(), Arc::downgrade(&state));
        Ok(state)
    }

    pub(super) fn candidate(&self, thread: &str) -> std::result::Result<Candidate, RpcError> {
        let state = self.state(thread)?;
        let generation = state.generation.load(Ordering::Acquire);
        Ok(Candidate { state, generation })
    }

    pub(super) async fn stop(&self) {
        self.tasks.stop().await;
    }
}

impl Gateway {
    pub(super) async fn rename_thread(self: &Arc<Self>, params: &Value) -> RpcResult {
        let thread = params["threadId"]
            .as_str()
            .filter(|id| !id.is_empty() && id.len() <= 512)
            .ok_or_else(|| RpcError::new(RpcCode::InvalidParams, "threadId is required"))?;
        let name = params["name"]
            .as_str()
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .ok_or_else(|| {
                RpcError::new(RpcCode::InvalidParams, "thread name must not be empty")
            })?;
        if name.len() > MAX_RENAME_NAME_BYTES {
            return Err(RpcError::new(
                RpcCode::InvalidParams,
                "thread name exceeds 4096 bytes",
            ));
        }
        let state = self.renames.state(thread)?;
        let admission = Arc::clone(&state.capacity)
            .try_acquire_owned()
            .map_err(|_| RpcError::capacity())?;
        state.generation.fetch_add(1, Ordering::AcqRel);
        let gateway = Arc::clone(self);
        let thread = thread.to_owned();
        let name = name.to_owned();
        let (reply, receiver) = oneshot::channel();
        if !self
            .renames
            .tasks
            .spawn("manual rename admission", async move {
                let result = async {
                    gateway
                        .commit_rename(&thread, &name, state, Rename::Manual, admission)
                        .await?
                        .ok_or_else(|| {
                            RpcError::new(RpcCode::Internal, "Manual rename was skipped")
                        })
                }
                .await;
                let _ = reply.send(result);
                Ok(())
            })
        {
            return Err(RpcError::draining());
        }
        receiver.await.map_err(|_| RpcError::draining())?
    }

    pub(super) async fn prepare_regenerate(
        self: &Arc<Self>,
        thread: &str,
    ) -> Result<(Candidate, String)> {
        let state = self
            .renames
            .state(thread)
            .map_err(|error| anyhow::anyhow!("rename admission failed: {error:?}"))?;
        let permit = Arc::clone(&state.capacity)
            .try_acquire_owned()
            .map_err(|_| anyhow::anyhow!("rename admission capacity reached"))?;
        let generation = state.generation.fetch_add(1, Ordering::AcqRel) + 1;
        let gateway = Arc::clone(self);
        let thread = thread.to_owned();
        let (reply, receiver) = oneshot::channel();
        if !self
            .renames
            .tasks
            .spawn("regenerate name admission", async move {
                let result = async {
                    let _guard =
                        tokio::time::timeout(CALLER_WAIT, Arc::clone(&state.serial).lock_owned())
                            .await?;
                    anyhow::ensure!(
                        state.generation.load(Ordering::Acquire) == generation,
                        "a newer rename superseded regeneration"
                    );
                    let header = gateway.review_header(&thread).await?;
                    let header = &header["thread"];
                    anyhow::ensure!(
                        header["id"].as_str() == Some(thread.as_str())
                            && header["ephemeral"].as_bool() == Some(false),
                        "conversation is unavailable"
                    );
                    let previous = super::conversation_review::effective_title(header)
                        .filter(|title| !title.trim().is_empty())
                        .context("the conversation has nothing to name yet")?
                        .to_owned();
                    anyhow::ensure!(
                        state.generation.load(Ordering::Acquire) == generation,
                        "a newer rename superseded regeneration"
                    );
                    Ok((Candidate { state, generation }, previous))
                }
                .await;
                drop(permit);
                let _ = reply.send(result);
                Ok(())
            })
        {
            anyhow::bail!("rename owner is shutting down");
        }
        receiver.await.context("regenerate name admission ended")?
    }

    pub(super) async fn rename_automatically(
        self: &Arc<Self>,
        thread: &str,
        name: &str,
        previous: &str,
        candidate: Candidate,
        requested: bool,
    ) -> Result<Option<Value>> {
        if previous.len() > MAX_RENAME_NAME_BYTES {
            anyhow::bail!("previous title exceeds the rename comparison budget of 4096 bytes");
        }
        let rename = Rename::Automatic {
            generation: candidate.generation,
            previous: previous.to_owned(),
            requested,
        };
        let permit = Arc::clone(&candidate.state.capacity)
            .try_acquire_owned()
            .map_err(|_| anyhow::anyhow!("rename admission capacity reached"))?;
        self.commit_rename(thread, name, candidate.state, rename, permit)
            .await
            .map_err(|error| anyhow::anyhow!("title rename failed: {error:?}"))
    }

    async fn commit_rename(
        self: &Arc<Self>,
        thread: &str,
        name: &str,
        state: Arc<RenameState>,
        rename: Rename,
        permit: OwnedSemaphorePermit,
    ) -> std::result::Result<Option<Value>, RpcError> {
        if name.len() > MAX_RENAME_NAME_BYTES {
            return Err(RpcError::new(
                RpcCode::InvalidParams,
                "thread name exceeds 4096 bytes",
            ));
        }
        let deadline = tokio::time::Instant::now() + CALLER_WAIT;
        let serial = tokio::time::timeout_at(deadline, Arc::clone(&state.serial).lock_owned())
            .await
            .map_err(|_| RpcError::capacity())?;
        let gateway = Arc::clone(self);
        let thread = thread.to_owned();
        let name = name.to_owned();
        let (reply, receiver) = oneshot::channel();
        if !self.renames.tasks.spawn("conversation rename", async move {
            let _permit = permit;
            let _serial = serial;
            let result = gateway.apply_rename(&thread, &name, &state, rename).await;
            let outcome = match &result {
                Ok(Some(_)) => "acknowledged",
                Ok(None) => "skipped",
                Err(_) => "failed",
            };
            let caller_ended = reply.send(result).is_err();
            gateway.journal.push(
                "conversationRenameCompleted",
                json!({
                    "threadId":thread, "outcome":outcome, "callerEnded":caller_ended
                }),
            );
            Ok(())
        }) {
            return Err(RpcError::draining());
        }
        match tokio::time::timeout_at(deadline, receiver).await {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => Err(RpcError::draining()),
            Err(_) => Err(RpcError::new(
                RpcCode::Unavailable,
                "The rename is still pending; refresh the name before retrying",
            )
            .with_data(RpcData::Raw(
                json!({"kind":"renameAcknowledgementUnknown", "retryable":false}),
            ))),
        }
    }

    async fn apply_rename(
        &self,
        thread: &str,
        name: &str,
        state: &RenameState,
        rename: Rename,
    ) -> std::result::Result<Option<Value>, RpcError> {
        if self.is_draining() {
            return Err(RpcError::draining());
        }
        if let Rename::Automatic {
            generation,
            previous,
            requested,
        } = &rename
        {
            let current =
                || state.generation.load(Ordering::Acquire) == *generation && !self.is_draining();
            if !current() {
                return Ok(None);
            }
            let protection = self
                .marks
                .title_protection(thread.to_owned(), crate::time::unix_seconds() as i64)
                .await
                .map_err(RpcError::from)?;
            if !requested && protection.title_exclusion().is_some() {
                return Ok(None);
            }
            let header = self.review_header(thread).await.map_err(RpcError::from)?;
            if !current()
                || super::conversation_review::effective_title(&header["thread"])
                    != Some(previous.as_str())
            {
                return Ok(None);
            }
        }
        let manual = matches!(rename, Rename::Manual);
        let previous = if manual {
            let (previous, delta) = self
                .marks
                .record_manual_name(thread.to_owned(), crate::time::unix_seconds() as i64)
                .await
                .map_err(RpcError::from)?;
            if let Some(delta) = delta {
                self.publish_marks(&delta).await;
            }
            previous
        } else {
            true
        };
        let response = match self
            .write_thread_name(&json!({"threadId":thread, "name":name}))
            .await
        {
            Ok(response) => response,
            Err(failure) => {
                if matches!(failure, RenameFailure::Definite(_))
                    && !previous
                    && let Some(delta) = self
                        .marks
                        .clear_manual_name(thread.to_owned(), crate::time::unix_seconds() as i64)
                        .await
                        .map_err(RpcError::from)?
                {
                    self.publish_marks(&delta).await;
                }
                return Err(failure.into_error());
            }
        };
        if matches!(
            rename,
            Rename::Automatic {
                requested: true,
                ..
            }
        ) && let Some(delta) = self
            .marks
            .clear_manual_name(thread.to_owned(), crate::time::unix_seconds() as i64)
            .await
            .map_err(RpcError::from)?
        {
            self.publish_marks(&delta).await;
        }
        Ok(Some(response))
    }

    pub(super) async fn write_thread_name(
        &self,
        params: &Value,
    ) -> std::result::Result<Value, RenameFailure> {
        let thread = params["threadId"].as_str().unwrap_or_default();
        match ConversationProvider::for_thread(thread) {
            ConversationProvider::Claude => self.claude_thread_set_name(params).await,
            ConversationProvider::Codex => {
                self.call_control_until_reply("thread/name/set", params.clone())
                    .await
            }
            ConversationProvider::Antigravity => {
                let provider = self.antigravity().ok_or_else(|| {
                    RenameFailure::Definite(RpcError::new(
                        RpcCode::Unavailable,
                        "Gemini is unavailable",
                    ))
                })?;
                provider
                    .rename(thread, params["name"].as_str().unwrap_or_default())
                    .await
                    .map(|()| json!({}))
                    .map_err(RenameFailure::Definite)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::notifications::history::NotificationOrigin;
    use crate::test_support::{FakeControl, TestGateway};

    async fn next_request(control: &mut FakeControl) -> Value {
        serde_json::from_str(&control.requests.recv().await.unwrap()).unwrap()
    }

    async fn reply(gateway: &Arc<Gateway>, request: &Value, mut body: Value) {
        body["id"] = request["id"].clone();
        gateway
            .handle_control_text(
                body.to_string(),
                NotificationOrigin::Control { opened_after: 0 },
            )
            .await;
    }

    async fn answer(gateway: &Arc<Gateway>, control: &mut FakeControl, body: Value) -> Value {
        let request = next_request(control).await;
        reply(gateway, &request, body).await;
        request
    }

    #[tokio::test]
    async fn a_lost_provider_reply_keeps_manual_name_protection() {
        let gateway = TestGateway::new();
        let mut control = FakeControl::attach(&gateway, 8).await;
        let rename = tokio::spawn({
            let gateway = gateway.clone();
            async move {
                gateway
                    .rename_thread(&json!({"threadId":"thread","name":"Manual"}))
                    .await
            }
        });
        next_request(&mut control).await;
        gateway.control_requests.lock().unwrap().clear();
        assert!(rename.await.unwrap().is_err());
        assert!(gateway.marks.read(2).await.unwrap().threads["thread"].manual_name);
    }

    #[tokio::test]
    async fn rejected_manual_rename_preserves_the_previous_protection_state() {
        let gateway = TestGateway::new();
        let mut control = FakeControl::attach(&gateway, 8).await;
        let manual = tokio::spawn({
            let gateway = gateway.clone();
            async move {
                gateway
                    .rename_thread(&json!({"threadId":"thread","name":"Name"}))
                    .await
            }
        });
        answer(
            &gateway,
            &mut control,
            json!({"error":{"code":-32602,"message":"not started"}}),
        )
        .await;
        assert_eq!(
            manual.await.unwrap().unwrap_err().code,
            RpcCode::InvalidParams
        );
        assert!(
            gateway
                .marks
                .read(2)
                .await
                .unwrap()
                .threads
                .get("thread")
                .is_none_or(|mark| !mark.manual_name)
        );
    }

    #[tokio::test]
    async fn regeneration_preserves_protection_on_failure_and_clears_it_after_success() {
        for outcome in ["rejected", "unknown", "success"] {
            let successful = outcome == "success";
            let gateway = TestGateway::new();
            gateway
                .marks
                .record_manual_name("thread".into(), 1)
                .await
                .unwrap();
            let candidate = gateway.renames.candidate("thread").unwrap();
            let mut control = FakeControl::attach(&gateway, 8).await;
            let rename = tokio::spawn({
                let gateway = gateway.clone();
                async move {
                    gateway
                        .rename_automatically("thread", "New", "Old", candidate, true)
                        .await
                }
            });
            answer(
                &gateway,
                &mut control,
                json!({"result":{"thread":{"name":"Old"}}}),
            )
            .await;
            let write = next_request(&mut control).await;
            assert!(gateway.marks.read(2).await.unwrap().threads["thread"].manual_name);
            if outcome == "unknown" {
                gateway.control_requests.lock().unwrap().clear();
            } else {
                let response = if successful {
                    json!({"result":{}})
                } else {
                    json!({"error":{"code":-32603,"message":"rejected"}})
                };
                reply(&gateway, &write, response).await;
            }
            assert_eq!(rename.await.unwrap().is_ok(), successful);
            assert_eq!(
                gateway
                    .marks
                    .read(2)
                    .await
                    .unwrap()
                    .threads
                    .get("thread")
                    .is_some_and(|mark| mark.manual_name),
                !successful
            );
        }
    }

    #[tokio::test(start_paused = true)]
    async fn rename_review_a_stalled_thread_has_one_successor_and_other_threads_can_rename() {
        let gateway = TestGateway::new();
        let mut control = FakeControl::attach(&gateway, 8).await;
        let first = tokio::spawn({
            let gateway = gateway.clone();
            async move {
                gateway
                    .rename_thread(&json!({"threadId":"stalled","name":"First"}))
                    .await
            }
        });
        let request = next_request(&mut control).await;
        assert_eq!(request["params"]["name"], "First");
        let second = tokio::spawn({
            let gateway = gateway.clone();
            async move {
                gateway
                    .rename_thread(&json!({"threadId":"stalled","name":"Second"}))
                    .await
            }
        });
        let state = gateway.renames.state("stalled").unwrap();
        while state.capacity.available_permits() != 0 {
            tokio::task::yield_now().await;
        }
        for _ in 0..16 {
            let error = gateway
                .rename_thread(&json!({"threadId":"stalled","name":"Rejected"}))
                .await
                .unwrap_err();
            assert_eq!(error.code, RpcCode::Capacity);
        }
        let other = tokio::spawn({
            let gateway = gateway.clone();
            async move {
                gateway
                    .rename_thread(&json!({"threadId":"other","name":"Independent"}))
                    .await
            }
        });
        let request = next_request(&mut control).await;
        assert_eq!(request["params"]["threadId"], "other");
        reply(&gateway, &request, json!({"result":{}})).await;
        assert!(other.await.unwrap().is_ok());
        tokio::time::advance(Duration::from_secs(31)).await;
        assert_eq!(first.await.unwrap().unwrap_err().code, RpcCode::Unavailable);
        assert_eq!(second.await.unwrap().unwrap_err().code, RpcCode::Capacity);
        assert_eq!(state.capacity.available_permits(), 1);
        gateway.renames.stop().await;
        assert_eq!(state.capacity.available_permits(), 2);
    }
}
