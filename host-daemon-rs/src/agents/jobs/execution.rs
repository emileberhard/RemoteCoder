use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{Context, Result, bail};

use super::antigravity::Attempt;
use super::model::*;
use super::owner::{JobOwner, now_ms};
use super::result::{bounded_result, git_snapshot};
use super::store::fingerprint;
use crate::gateway::Gateway;
use crate::providers::claude::ClaudeJobInspection;
use crate::providers::claude::conversation_index::job::JobHandle;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct UnappliedStop {
    pub thread_id: String,
    pub turn_id: Option<String>,
    pub reason: String,
}

impl UnappliedStop {
    pub(crate) fn blocks_turn(&self, thread_id: &str, turn_id: &str) -> bool {
        self.thread_id == thread_id && self.turn_id.as_deref().is_none_or(|bound| bound == turn_id)
    }
}

impl JobOwner {
    pub(crate) fn coordination_socket(&self) -> Result<PathBuf> {
        Ok(super::routes::scoped_socket(self.root.as_deref().context(
            "delegated jobs require persistent gateway state",
        )?))
    }

    pub(super) async fn reconcile_job(&self, id: JobId) -> Result<bool> {
        let execution = self.reconcile_execution(id.clone()).await;
        let gateway = self.gateway()?;
        let job = self.store().await?.retarget_delivery(id).await?;
        if !matches!(&job.recipient, Recipient::Remote {host,..} if gateway.remote_receiver_active(host).await?)
        {
            self.deliver_obligations(job).await?;
        }
        execution
    }

    async fn reconcile_execution(&self, id: JobId) -> Result<bool> {
        let gateway = self.gateway()?;
        let store = self.store().await?;
        for _ in 0..8 {
            let job = store.read(id.clone()).await?;
            if let ExecutionState::Terminal { terminal } = &job.execution {
                if terminal.cleanup == CleanupState::Pending {
                    let agent = store.agent(job.agent_id.clone()).await?;
                    let ConversationBinding::Known { conversation } = agent.conversation else {
                        bail!("terminal provider cleanup has no exact conversation");
                    };
                    gateway
                        .job_claude()?
                        .acknowledge_job_terminal(
                            &id,
                            &conversation,
                            &self.evidence_file(&id).await?,
                        )
                        .await?;
                    store
                        .complete_cleanup(id.clone(), job.revision, now_ms())
                        .await?;
                    continue;
                }
                return Ok(false);
            }
            if job.source == JobSource::Runtime && matches!(job.spec, SpecEvidence::Unknown { .. })
            {
                if !gateway.is_draining() {
                    self.reconcile_native(&job).await?;
                }
                return Ok(false);
            }
            if matches!(job.stop, StopState::Requested { .. }) {
                self.stop_execution(&gateway, &job).await?;
                let effects = if matches!(
                    job.execution,
                    ExecutionState::Admitted
                        | ExecutionState::WaitingForProvider { .. }
                        | ExecutionState::Bound { .. }
                ) {
                    EffectEvidence::NotStarted
                } else {
                    EffectEvidence::MayHaveRun
                };
                self.finalize(
                    &job,
                    job.execution.binding().cloned(),
                    JobOutcome::Stopped { effects },
                    ResultEvidence::Unavailable {
                        reason: "work was explicitly stopped; partial effects may remain".into(),
                    },
                )
                .await?;
                continue;
            }
            if job.source == JobSource::Imported || gateway.is_draining() {
                return Ok(false);
            }
            let SpecEvidence::Known { spec } = &job.spec else {
                bail!("unfinished runtime job has no execution specification");
            };
            let retry_spec = (!job.provider_retries.is_empty()).then(|| continuation_spec(spec));
            let spec = retry_spec.as_ref().unwrap_or(spec);
            match &job.execution {
                ExecutionState::Admitted | ExecutionState::WaitingForProvider { .. } => {
                    let provider = spec.settings.provider();
                    if !gateway.job_provider_ready(provider).await {
                        if matches!(job.execution, ExecutionState::Admitted) {
                            store
                                .advance(
                                    id.clone(),
                                    job.revision,
                                    ExecutionState::WaitingForProvider { provider },
                                    now_ms(),
                                )
                                .await?;
                        }
                        return Ok(true);
                    }
                    let agent = store.agent(job.agent_id.clone()).await?;
                    let conversation = match agent.conversation {
                        ConversationBinding::Known { conversation } => conversation,
                        ConversationBinding::Unknown { .. } => match spec.settings.provider() {
                            Provider::Codex => super::codex::create(&gateway, spec).await?,
                            Provider::Claude => gateway.job_new_claude_conversation()?,
                            Provider::Antigravity => {
                                match super::antigravity::create(&gateway, &job.job_id, spec)
                                    .await?
                                {
                                    Attempt::Done(conversation) => conversation,
                                    Attempt::Refused(reason) => {
                                        self.refuse(&job, reason).await?;
                                        continue;
                                    }
                                }
                            }
                        },
                    };
                    store
                        .bind(id.clone(), job.revision, conversation, now_ms())
                        .await?;
                }
                ExecutionState::RetryWaiting {
                    binding,
                    retry_at_ms,
                } => {
                    if now_ms() < *retry_at_ms
                        || !self
                            .retry_release
                            .admit(gateway.inference_reachable())
                            .await
                    {
                        return Ok(true);
                    }
                    store
                        .advance(
                            id.clone(),
                            job.revision,
                            ExecutionState::Dispatching {
                                conversation: binding.conversation.clone(),
                                input_id: job.current_input_id(),
                            },
                            now_ms(),
                        )
                        .await?;
                }
                ExecutionState::Bound { conversation } => {
                    if conversation.provider == Provider::Claude && job.previous_job_id.is_none() {
                        gateway
                            .job_claude()?
                            .record_job_session(&conversation.thread_id, &job.job_id)
                            .await?;
                    }
                    self.ensure_endpoint().await?;
                    store
                        .advance(
                            id.clone(),
                            job.revision,
                            ExecutionState::Dispatching {
                                conversation: conversation.clone(),
                                input_id: job.current_input_id(),
                            },
                            now_ms(),
                        )
                        .await?;
                    let current = store.read(id.clone()).await?;
                    if matches!(current.stop, StopState::Requested { .. }) {
                        continue;
                    }
                    let binding = match conversation.provider {
                        Provider::Codex => super::codex::start(&gateway, &current).await,
                        Provider::Antigravity => {
                            match super::antigravity::start(&gateway, store, &current).await? {
                                Some(Attempt::Done(binding)) => Ok(binding),
                                Some(Attempt::Refused(reason)) => {
                                    self.refuse(&current, reason).await?;
                                    continue;
                                }
                                None => continue,
                            }
                        }
                        Provider::Claude => {
                            let Some(binding) = gateway
                                .job_claude()?
                                .start_job(
                                    JobHandle {
                                        job_id: id.clone(),
                                        evidence_path: self.evidence_file(&id).await?,
                                    },
                                    conversation,
                                    spec,
                                    job.inherit_claude_selection,
                                    &input_id(&current)?,
                                    &self.coordination_socket()?,
                                )
                                .await
                                .transpose()
                            else {
                                continue;
                            };
                            binding
                        }
                    };
                    match binding {
                        Ok(binding) => {
                            store
                                .advance(
                                    id.clone(),
                                    current.revision,
                                    ExecutionState::Running { binding },
                                    now_ms(),
                                )
                                .await?;
                        }
                        Err(error) => {
                            self.record_unknown(
                                &current,
                                format!("dispatch acknowledgement is unresolved: {error:#}"),
                            )
                            .await?;
                            return Ok(true);
                        }
                    }
                }
                _ => {
                    self.ensure_endpoint().await?;
                    let evidence = self.inspect(&gateway, &job).await?;
                    match evidence {
                        Inspection::PreparedRecovery { recovery_input_id } => {
                            let identity = job
                                .execution
                                .conversation()
                                .context("prepared recovery has no conversation")?;
                            anyhow::ensure!(
                                identity.provider == Provider::Claude,
                                "prepared recovery belongs to another provider"
                            );
                            gateway
                                .job_claude()?
                                .recover_job(
                                    &id,
                                    identity,
                                    spec,
                                    &recovery_input_id,
                                    &self.coordination_socket()?,
                                    &self.evidence_file(&id).await?,
                                )
                                .await?;
                        }
                        Inspection::RetryableInput {
                            conversation: target,
                            input_id: retained,
                        } => {
                            anyhow::ensure!(
                                job.execution.conversation() == Some(&target)
                                    && retained == input_id(&job)?,
                                "retryable input proof does not match the retained job"
                            );
                            let binding = match target.provider {
                                Provider::Codex => super::codex::start(&gateway, &job).await?,
                                Provider::Antigravity => {
                                    match super::antigravity::start(&gateway, store, &job).await? {
                                        Some(Attempt::Done(binding)) => binding,
                                        Some(Attempt::Refused(reason)) => {
                                            self.refuse(&job, reason).await?;
                                            continue;
                                        }
                                        None => continue,
                                    }
                                }
                                Provider::Claude => {
                                    bail!("retryable input proof does not match the retained job")
                                }
                            };
                            store
                                .advance(
                                    id.clone(),
                                    job.revision,
                                    ExecutionState::Running { binding },
                                    now_ms(),
                                )
                                .await?;
                        }
                        Inspection::Prepared => {
                            let Some(conversation) = job.execution.conversation() else {
                                return Ok(false);
                            };
                            let binding = match conversation.provider {
                                Provider::Codex => super::codex::start(&gateway, &job).await?,
                                Provider::Claude => {
                                    let Some(binding) = gateway
                                        .job_claude()?
                                        .start_job(
                                            JobHandle {
                                                job_id: id.clone(),
                                                evidence_path: self.evidence_file(&id).await?,
                                            },
                                            conversation,
                                            spec,
                                            job.inherit_claude_selection,
                                            &input_id(&job)?,
                                            &self.coordination_socket()?,
                                        )
                                        .await?
                                    else {
                                        continue;
                                    };
                                    binding
                                }
                                Provider::Antigravity => {
                                    bail!("Antigravity jobs have no prepared dispatch")
                                }
                            };
                            store
                                .advance(
                                    id.clone(),
                                    job.revision,
                                    ExecutionState::Running { binding },
                                    now_ms(),
                                )
                                .await?;
                        }
                        Inspection::Running { binding } => {
                            if matches!(&job.execution, ExecutionState::Running { binding: current } if current == &binding)
                            {
                                return Ok(false);
                            }
                            store
                                .advance(
                                    id.clone(),
                                    job.revision,
                                    ExecutionState::Running { binding },
                                    now_ms(),
                                )
                                .await?;
                            return Ok(false);
                        }
                        Inspection::Recoverable { binding } => {
                            if !gateway
                                .job_provider_recovery_complete(binding.conversation.provider)
                                .await?
                            {
                                return Ok(true);
                            }
                            let recovery_input_id = (binding.conversation.provider
                                == Provider::Claude)
                                .then(crate::ids::new_session_uuid);
                            let recovering = store
                                .advance(
                                    id.clone(),
                                    job.revision,
                                    ExecutionState::Recovering {
                                        binding: binding.clone(),
                                        recovery_input_id: recovery_input_id.clone(),
                                    },
                                    now_ms(),
                                )
                                .await?;
                            match binding.conversation.provider {
                                Provider::Codex => {
                                    super::codex::recover(&gateway, &recovering).await?;
                                }
                                Provider::Antigravity => {
                                    bail!("Antigravity jobs are never recovered by resending input")
                                }
                                Provider::Claude => {
                                    gateway
                                        .job_claude()?
                                        .recover_job(
                                            &id,
                                            &binding.conversation,
                                            spec,
                                            recovery_input_id.as_deref().context(
                                                "Claude recovery input identity is missing",
                                            )?,
                                            &self.coordination_socket()?,
                                            &self.evidence_file(&id).await?,
                                        )
                                        .await?;
                                }
                            }
                        }
                        Inspection::Pending { reason } => {
                            self.record_pending(&job, reason).await?;
                            return Ok(true);
                        }
                        Inspection::Unknown { reason } => {
                            self.record_unknown(&job, reason).await?;
                            return Ok(false);
                        }
                        Inspection::TransientFailure { binding, reason } => {
                            let at = now_ms();
                            let retry_at = super::retry::retry_at_ms(
                                at,
                                job.provider_retries.len(),
                                getrandom::u64().expect("operating system entropy"),
                            );
                            store
                                .schedule_provider_retry(
                                    id.clone(),
                                    job.revision,
                                    binding,
                                    reason,
                                    retry_at,
                                    at,
                                )
                                .await?;
                            return Ok(true);
                        }
                        Inspection::Finished {
                            binding,
                            outcome,
                            result,
                        } => {
                            let execution = binding.or_else(|| job.execution.binding().cloned());
                            self.finalize(&job, execution, outcome, result).await?;
                        }
                    }
                }
            }
        }
        Ok(true)
    }

    async fn refuse(&self, job: &JobRecord, reason: String) -> Result<()> {
        self.finalize(
            job,
            job.execution.binding().cloned(),
            JobOutcome::Failed {
                reason: reason.clone(),
            },
            ResultEvidence::Unavailable {
                reason: format!("the provider refused the job before sending it: {reason}"),
            },
        )
        .await
    }

    async fn evidence_file(&self, id: &JobId) -> Result<PathBuf> {
        Ok(self
            .store()
            .await?
            .evidence_root(id.clone())
            .await?
            .join("provider.json"))
    }

    async fn inspect(&self, gateway: &Arc<Gateway>, job: &JobRecord) -> Result<Inspection> {
        let identity = job
            .execution
            .conversation()
            .context("job has no exact provider conversation")?;
        match identity.provider {
            Provider::Codex => super::codex::inspect(gateway, job).await,
            Provider::Antigravity => super::antigravity::inspect(gateway, job).await,
            Provider::Claude => {
                if matches!(job.execution, ExecutionState::Dispatching { .. })
                    && let Some(previous) = job.provider_retries.last()
                {
                    let SpecEvidence::Known { spec } = &job.spec else {
                        bail!("Claude provider retry has no specification");
                    };
                    gateway
                        .job_claude()?
                        .prepare_job_retry(
                            &job.job_id,
                            &previous.binding,
                            &continuation_spec(spec),
                            &job.current_input_id(),
                            &self.evidence_file(&job.job_id).await?,
                        )
                        .await?;
                }
                Ok(
                    match gateway
                        .job_claude()?
                        .inspect_job(
                            &job.job_id,
                            identity,
                            &self.evidence_file(&job.job_id).await?,
                        )
                        .await?
                    {
                        ClaudeJobInspection::Prepared => Inspection::Prepared,
                        ClaudeJobInspection::PreparedRecovery { recovery_input_id } => {
                            Inspection::PreparedRecovery { recovery_input_id }
                        }
                        ClaudeJobInspection::Running { binding } => Inspection::Running { binding },
                        ClaudeJobInspection::Recoverable { binding } => {
                            Inspection::Recoverable { binding }
                        }
                        ClaudeJobInspection::Unknown { reason } => Inspection::Unknown { reason },
                        ClaudeJobInspection::Finished {
                            binding,
                            outcome,
                            candidate,
                        } => {
                            let transient = matches!(outcome, JobOutcome::Failed { .. })
                                && candidate
                                    .as_ref()
                                    .is_some_and(|candidate| candidate.transient_failure());
                            if transient
                                && job.provider_retries.len() < super::retry::MAX_PROVIDER_RETRIES
                            {
                                Inspection::TransientFailure {
                                    binding: binding.context(
                                        "Claude terminal retry has no exact execution binding",
                                    )?,
                                    reason: candidate
                                        .as_ref()
                                        .and_then(|candidate| candidate.failure.clone())
                                        .context(
                                            "Claude transient failure has no terminal reason",
                                        )?,
                                }
                            } else {
                                Inspection::Finished {
                                    binding: None,
                                    outcome: match outcome {
                                        JobOutcome::Failed { reason } if transient => {
                                            JobOutcome::Failed {
                                                reason: format!(
                                                    "provider retry budget exhausted after {} retries: {reason}",
                                                    job.provider_retries.len()
                                                ),
                                            }
                                        }
                                        other => other,
                                    },
                                    result: match candidate.and_then(|candidate| {
                                        candidate.text.map(|text| (text, candidate.truncated))
                                    }) {
                                        Some((text, truncated)) => ResultEvidence::Available {
                                            result: bounded_result(text, truncated)?,
                                        },
                                        None => ResultEvidence::Unavailable {
                                            reason: "provider ended without a final text result"
                                                .into(),
                                        },
                                    },
                                }
                            }
                        }
                    },
                )
            }
        }
    }

    async fn stop_execution(&self, gateway: &Arc<Gateway>, job: &JobRecord) -> Result<()> {
        if job.source == JobSource::Imported || matches!(job.spec, SpecEvidence::Unknown { .. }) {
            return Ok(());
        }
        if matches!(
            job.execution,
            ExecutionState::Admitted
                | ExecutionState::WaitingForProvider { .. }
                | ExecutionState::Bound { .. }
                | ExecutionState::RetryWaiting { .. }
                | ExecutionState::Terminal { .. }
        ) {
            return Ok(());
        }
        let Some(identity) = job.execution.conversation() else {
            if job.source == JobSource::Imported {
                return Ok(());
            }
            bail!("running job's exact provider identity is unresolved; Stop remains recorded");
        };
        match identity.provider {
            Provider::Codex => super::codex::stop(gateway, job).await,
            Provider::Antigravity => super::antigravity::stop(gateway, job).await,
            Provider::Claude => {
                gateway
                    .job_claude()?
                    .stop_job(
                        &job.job_id,
                        identity,
                        &self.evidence_file(&job.job_id).await?,
                    )
                    .await
            }
        }
    }

    pub(crate) async fn apply_pending_stops(
        &self,
        provider: Provider,
    ) -> Result<Vec<UnappliedStop>> {
        let mut unapplied = Vec::new();
        if self.root.is_none() {
            return Ok(unapplied);
        }
        let _operations = self.operations.write().await;
        let store = self.store().await?;
        let gateway = self.gateway()?;
        for id in store.pending_ids().await? {
            let job = store.read(id).await?;
            let Some(identity) = job
                .execution
                .conversation()
                .filter(|identity| identity.provider == provider)
            else {
                continue;
            };
            if !matches!(job.stop, StopState::Requested { .. }) {
                continue;
            }
            if let Err(error) = self.stop_execution(&gateway, &job).await {
                let reason = format!("{error:#}");
                tracing::warn!(
                    job_id = job.job_id.as_str(),
                    thread_id = %identity.thread_id,
                    error = %reason,
                    "recorded Stop could not be applied before recovery; the stopped work will not resume"
                );
                unapplied.push(UnappliedStop {
                    thread_id: identity.thread_id.clone(),
                    turn_id: match &job.execution {
                        ExecutionState::Running { binding } => Some(binding.turn_id.clone()),
                        _ => None,
                    },
                    reason,
                });
            }
        }
        Ok(unapplied)
    }

    async fn record_pending(&self, job: &JobRecord, reason: String) -> Result<()> {
        if matches!(&job.execution, ExecutionState::Unknown { reason: current, .. } if current == &reason)
        {
            return Ok(());
        }
        self.store()
            .await?
            .record_uncertainty(job.job_id.clone(), job.revision, reason, None, now_ms())
            .await?;
        self.dirty();
        Ok(())
    }

    pub(super) async fn record_unknown(&self, job: &JobRecord, reason: String) -> Result<()> {
        let has_receiver = matches!(
            job.recipient,
            Recipient::Conversation { .. } | Recipient::Remote { .. }
        );
        if matches!(&job.execution, ExecutionState::Unknown { reason: current, .. } if current == &reason)
            && (!has_receiver || !job.notices.is_empty())
        {
            return Ok(());
        }
        let notice = if has_receiver {
            let host = self.gateway()?.job_host_name()?;
            let stop = if matches!(job.spec, SpecEvidence::Unknown { .. }) {
                "Stop native execution through its exact conversation in the owning client."
            } else {
                "Explicit Stop remains available."
            };
            Some(crate::agents::envelope::message(
                &format!("{}:notice:observation", job.job_id.as_str()),
                &crate::agents::envelope::Sender {
                    agent_id: job.job_id.as_str(),
                    provider: provider(job)?.as_str(),
                    host: &host,
                    reply_tool: "message_agent",
                    reply_target: job.job_id.as_str(),
                },
                &format!(
                    "The outcome of delegated job {} is not yet known. This is an interim notice, not a final result. The runtime retains its identity and evidence and will report completion only when it is known. Inspect it with list_agents {} --json. {stop} Reason: {reason}",
                    job.job_id.as_str(),
                    job.job_id.as_str()
                ),
            )?)
        } else {
            None
        };
        self.store()
            .await?
            .record_uncertainty(job.job_id.clone(), job.revision, reason, notice, now_ms())
            .await?;
        self.dirty();
        Ok(())
    }

    pub(super) async fn finalize(
        &self,
        job: &JobRecord,
        execution: Option<ExecutionBinding>,
        outcome: JobOutcome,
        result: ResultEvidence,
    ) -> Result<()> {
        let result = match result {
            ResultEvidence::Available { result } => ResultEvidence::Available {
                result: bounded_result(result.text, result.truncated)?,
            },
            other => other,
        };
        let git = match &job.spec {
            SpecEvidence::Known { spec } => git_snapshot(&spec.cwd).await,
            _ => GitSnapshot::Unknown {
                reason: "job working directory is unresolved".into(),
            },
        };
        let completion = match &job.recipient {
            Recipient::None => Completion::NotRequired,
            _ => {
                let gateway = self.gateway()?;
                let text = crate::agents::envelope::completion(
                    &job.job_id,
                    provider(job)?,
                    &gateway.host_identity().await?.host_id,
                    &outcome,
                    &result,
                    &git,
                    if job.source == JobSource::Runtime
                        && matches!(job.spec, SpecEvidence::Unknown { .. })
                    {
                        crate::agents::envelope::CompletionFollowup::Message
                    } else {
                        crate::agents::envelope::CompletionFollowup::Continue
                    },
                )?;
                Completion::Required {
                    payload: CompletionPayload::Prepared {
                        delivery_id: format!("{}:completion", job.job_id.as_str()),
                        fingerprint: fingerprint(text.as_bytes()),
                        text,
                    },
                    delivery: DeliveryState::Pending,
                }
            }
        };
        let cleanup = if job.source == JobSource::Runtime
            && matches!(job.spec, SpecEvidence::Known { .. })
            && job
                .execution
                .conversation()
                .is_some_and(|identity| identity.provider == Provider::Claude)
            && !matches!(
                job.execution,
                ExecutionState::Admitted
                    | ExecutionState::WaitingForProvider { .. }
                    | ExecutionState::Bound { .. }
            ) {
            CleanupState::Pending
        } else {
            CleanupState::Complete
        };
        let terminal = Terminal {
            at_ms: Some(now_ms()),
            execution,
            git,
            outcome,
            result,
            completion,
            cleanup,
        };
        self.store()
            .await?
            .advance(
                job.job_id.clone(),
                job.revision,
                ExecutionState::Terminal { terminal },
                now_ms(),
            )
            .await?;
        Ok(())
    }
}

fn input_id(job: &JobRecord) -> Result<String> {
    match &job.execution {
        ExecutionState::Dispatching { input_id, .. } => Ok(input_id.clone()),
        ExecutionState::Running { binding } | ExecutionState::Recovering { binding, .. } => {
            Ok(binding.input_id.clone())
        }
        ExecutionState::Unknown { .. } => Ok(job.current_input_id()),
        _ => bail!("job has no dispatched input identity"),
    }
}

fn provider(job: &JobRecord) -> Result<Provider> {
    match &job.spec {
        SpecEvidence::Known { spec } => Ok(spec.settings.provider()),
        SpecEvidence::Expired { settings, .. } => Ok(settings.provider()),
        SpecEvidence::Unknown { .. } => job
            .execution
            .conversation()
            .map(|identity| identity.provider)
            .context("job provider is unresolved"),
    }
}

fn continuation_spec(spec: &JobSpec) -> JobSpec {
    JobSpec {
        prompt: super::retry::CONTINUATION_PROMPT.to_owned(),
        cwd: spec.cwd.clone(),
        settings: spec.settings.clone(),
        tool_scope: spec.tool_scope.clone(),
        title: spec.title.clone(),
    }
}

#[cfg(test)]
mod tests;
