use super::Gateway;
use super::chats::SubmitRequest;
use crate::agents::jobs::model::ConversationIdentity;
use crate::agents::jobs::store::waits::{PREFIX, WaitAction, WaitRecord, Wake};
use crate::chats::{Disposition, IfActive, InputRecord};
use crate::platform::process::ProcessInstance;
use crate::wire::agent_jobs::ScopedRequest;
use anyhow::{Context, Result, ensure};
use futures_util::{StreamExt, stream};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;

pub(super) const PRODUCER: &str = "commandWait";

impl Gateway {
    fn wait_chat(&self, thread: &str) -> String {
        self.switched_chat(thread)
            .unwrap_or_else(|| thread.to_owned())
    }

    pub(super) async fn wait_rpc(
        &self,
        runner: ProcessInstance,
        owner: ConversationIdentity,
        request: ScopedRequest,
    ) -> Result<Value> {
        let _operation = self.jobs.operations.read().await;
        ensure!(!self.is_draining(), "gateway draining");
        ensure!(
            self.jobs.agent_for_conversation(&owner).await?.is_none(),
            "agent wait is for top-level chats. In Claude Code, start the command with run_in_background: this job stays open until it ends and you get the result. In Codex or Gemini, wait for it in this turn, because the job ends with the turn"
        );
        let chat = self.wait_chat(&owner.thread_id);
        let _guard = self.jobs.claim_message(&format!("{PREFIX}{chat}")).await?;
        let store = self.jobs.store().await?;
        match request {
            ScopedRequest::RegisterWait { label } => {
                ensure!(
                    self.read_only_turn_root(&owner.thread_id).await?.is_none(),
                    "read-only turns cannot schedule a command wake"
                );
                ensure!(
                    owner == self.agent_conversation(&owner.thread_id)?,
                    "provider home changed"
                );
                let receipt = store
                    .register_wait(self.host_identity().await?, owner, chat, label, runner)
                    .await?;
                self.jobs.wait_changed.notify_one();
                Ok(receipt)
            }
            ScopedRequest::Waits { cancel } => {
                store
                    .waits(chat, cancel.map_or(WaitAction::List, WaitAction::Cancel))
                    .await
            }
            _ => unreachable!(),
        }
    }

    pub(super) async fn stop_waits(&self, thread: &str) {
        if let Some(store) = self.jobs.initialized_store()
            && let Err(error) = store.waits(self.wait_chat(thread), WaitAction::Stop).await
        {
            tracing::warn!(thread, %error, "Stop could not cancel pending command wakes");
        }
    }

    pub(crate) fn start_wait_driver(self: &Arc<Self>) -> Result<()> {
        let gateway = Arc::clone(self);
        let admitted = self.jobs.tasks.spawn_graceful("command_waits", move |shutdown| async move {
            while !gateway.is_draining() {
                let active = gateway.scan_command_waits().await.unwrap_or_else(|error| {
                    tracing::warn!(%error, "cannot inspect command waits");
                    true
                });
                tokio::select! {
                    _ = shutdown.cancelled() => break,
                    _ = gateway.jobs.wait_changed.notified() => {},
                    _ = tokio::time::sleep(Duration::from_secs(if active { 2 } else { 3600 })) => {}
                }
            }
            Ok(())
        });
        ensure!(admitted, "command wait driver closed");
        Ok(())
    }

    async fn scan_command_waits(self: &Arc<Self>) -> Result<bool> {
        let (ready, active) = self
            .jobs
            .store()
            .await?
            .scan_waits(crate::time::unix_millis())
            .await?;
        stream::iter(ready)
            .for_each_concurrent(16, |wait| async move {
                let _operation = self.jobs.operations.read().await;
                if !self.is_draining()
                    && let Err(error) = self.drive_wait(&wait).await
                {
                    tracing::warn!(id=%wait.id, %error, "command wake reconciliation pending");
                }
            })
            .await;
        Ok(active)
    }

    async fn drive_wait(self: &Arc<Self>, wait: &WaitRecord) -> Result<()> {
        let store = self.jobs.store().await?;
        let _guard = self
            .jobs
            .claim_message(&format!("{PREFIX}{}", wait.chat))
            .await?;
        let next = match &wait.wake {
            Wake::Attention { reason } => {
                self.surface_result(
                    &wait.id,
                    Some(&wait.chat),
                    &format!("{} · {reason} Check agent waits.", wait.label),
                )
                .await?;
                Wake::Failed {
                    reason: reason.clone(),
                }
            }
            Wake::Pending { text, .. } => {
                if !store.pending_wait(wait.id.clone()).await? || self.is_draining() {
                    return Ok(());
                }
                if self.host_identity().await? != wait.host
                    || self.agent_conversation(&wait.owner.thread_id)? != wait.owner
                    || self.wait_chat(&wait.owner.thread_id) != wait.chat
                    || self
                        .jobs
                        .agent_for_conversation(&wait.owner)
                        .await?
                        .is_some()
                {
                    Wake::Attention {
                        reason: "Wait owner changed. Wake withheld.".into(),
                    }
                } else {
                    let mut request = SubmitRequest::new(
                        &wait.chat,
                        &wait.id,
                        json!([{"type":"text","text":text}]),
                        IfActive::Steer,
                    );
                    if let Some(record) = self
                        .chats
                        .store
                        .input(&wait.chat, PRODUCER, &wait.id)
                        .await?
                        && record.disposition == Disposition::NotStarted
                        && record.retryable
                    {
                        request.retry_attempt = Some(record.attempt);
                    }
                    let reply = self
                        .submit_input(&wait.chat, PRODUCER, request)
                        .await?
                        .settled()
                        .await;
                    match Disposition::parse(
                        reply["disposition"]
                            .as_str()
                            .context("missing wake disposition")?,
                    )? {
                        Disposition::Accepted
                        | Disposition::Delivered
                        | Disposition::Recovering => Wake::Accepted,
                        Disposition::Claimed
                        | Disposition::Sending
                        | Disposition::Unknown
                        | Disposition::Wait => return Ok(()),
                        Disposition::Conflict if reply["reason"] == "activityAmbiguous" => {
                            return Ok(());
                        }
                        Disposition::NotStarted if reply["retryable"] == true => return Ok(()),
                        _ => Wake::Attention {
                            reason: "Conversation refused the wake.".into(),
                        },
                    }
                }
            }
            _ => return Ok(()),
        };
        store.update_wake(wait.id.clone(), next).await
    }

    pub(super) async fn attribute_wait(
        &self,
        record: &InputRecord,
        request: &SubmitRequest,
    ) -> Result<()> {
        if record.producer == PRODUCER {
            let store = self.jobs.store().await?;
            store
                .wait_input(
                    record,
                    request.input[0]["text"]
                        .as_str()
                        .context("missing wake text")?,
                )
                .await?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use crate::rpc::error::RpcCode;
    use crate::wire::agent_jobs::{Caller, MessageParams, MessageTarget};

    #[tokio::test]
    async fn manual_messages_cannot_claim_a_wait_receipt() {
        let directory = tempfile::tempdir().unwrap();
        let gateway = crate::test_support::TestGateway::with_native_runtime(directory.path());
        let id = format!("wait:{}", crate::ids::new_session_uuid());
        let error = gateway
            .job_message(MessageParams {
                target: MessageTarget::Parent,
                caller: Caller::Operator,
                delivery_id: id.clone(),
                text: "manual".into(),
            })
            .await
            .unwrap_err();
        assert_eq!(error.code, RpcCode::InvalidParams);
        assert!(error.message.contains("reserved"));
        assert!(
            gateway
                .jobs
                .store()
                .await
                .unwrap()
                .message(id)
                .await
                .is_err()
        );
    }
}
