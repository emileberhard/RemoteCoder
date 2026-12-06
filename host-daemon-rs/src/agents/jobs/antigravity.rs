use std::sync::Arc;

use anyhow::{Context, Result, bail, ensure};

use super::model::*;
use super::store::JobStore;
use crate::gateway::Gateway;
use crate::providers::antigravity::{Antigravity, JobRefusal, JobTurn};

pub(super) enum Attempt<T> {
    Done(T),
    Refused(String),
}

fn attempt<T>(result: Result<T, JobRefusal>) -> Result<Attempt<T>> {
    match result {
        Ok(value) => Ok(Attempt::Done(value)),
        Err(JobRefusal::Final(reason)) => Ok(Attempt::Refused(reason)),
        Err(JobRefusal::Retry(reason)) => bail!("Antigravity did not accept the job yet: {reason}"),
    }
}

pub(super) async fn create(
    gateway: &Gateway,
    job_id: &JobId,
    spec: &JobSpec,
) -> Result<Attempt<ConversationIdentity>> {
    let ExecutionSettings::Antigravity {
        model,
        effort,
        route,
    } = &spec.settings
    else {
        bail!("Antigravity conversation settings use another provider");
    };
    let provider = gateway.job_antigravity()?;
    let thread_id = Antigravity::job_thread_id(job_id.as_str());
    let opened = provider
        .open_job_thread(
            &thread_id,
            &spec.cwd,
            spec.title.as_deref(),
            model,
            effort.as_deref(),
            route.as_deref(),
        )
        .await;
    Ok(match attempt(opened)? {
        Attempt::Done(()) => Attempt::Done(gateway.agent_conversation(&thread_id)?),
        Attempt::Refused(reason) => Attempt::Refused(reason),
    })
}

pub(super) async fn start(
    gateway: &Gateway,
    store: &JobStore,
    job: &JobRecord,
) -> Result<Option<Attempt<ExecutionBinding>>> {
    ensure!(
        job.source == JobSource::Runtime,
        "imported input cannot be dispatched"
    );
    ensure!(
        job.provider_retries.is_empty(),
        "Antigravity jobs schedule no provider retries"
    );
    let (provider, conversation) = owner(gateway, job)?;
    let SpecEvidence::Known { spec } = &job.spec else {
        bail!("the original Antigravity input specification is unavailable");
    };
    if !matches!(spec.tool_scope, ToolScope::Full) {
        return Ok(Some(Attempt::Refused(
            "Antigravity does not support read-only job scope".into(),
        )));
    }
    let ExecutionSettings::Antigravity { model, effort, .. } = &spec.settings else {
        bail!("Antigravity job has settings for another provider");
    };
    let input_id = job.current_input_id();
    if let ExecutionState::Dispatching {
        input_id: retained, ..
    } = &job.execution
    {
        ensure!(retained == &input_id, "the retained input identity changed");
    }
    let Some(_admission) = store
        .dispatch_admission(job.job_id.clone(), job.revision)
        .await?
    else {
        return Ok(None);
    };
    let context = gateway
        .antigravity_session_links(&conversation.thread_id)
        .await
        .unwrap_or_default();
    let dispatched = provider
        .dispatch_job(
            &conversation.thread_id,
            &input_id,
            &spec.prompt,
            (model, effort.as_deref()),
            context,
            gateway.jobs.coordination_socket()?,
        )
        .await;
    Ok(Some(match attempt(dispatched)? {
        Attempt::Done(turn_id) => Attempt::Done(ExecutionBinding {
            conversation: conversation.clone(),
            input_id,
            turn_id,
        }),
        Attempt::Refused(reason) => Attempt::Refused(reason),
    }))
}

pub(super) async fn inspect(gateway: &Gateway, job: &JobRecord) -> Result<Inspection> {
    let (provider, conversation) = match owner(gateway, job) {
        Ok(owner) => owner,
        Err(error) => {
            return Ok(Inspection::Pending {
                reason: format!("{error:#}"),
            });
        }
    };
    let input_id = job.current_input_id();
    let turn = provider
        .inspect_job(&conversation.thread_id, &input_id)
        .await
        .map_err(|error| anyhow::anyhow!("{}", error.message))?;
    let binding = |turn_id: String| ExecutionBinding {
        conversation: conversation.clone(),
        input_id: input_id.clone(),
        turn_id,
    };
    let checked = |turn_id: String| -> Result<ExecutionBinding> {
        let binding = binding(turn_id);
        if let Some(retained) = job.execution.binding() {
            ensure!(
                retained == &binding,
                "the Antigravity turn changed the job's execution binding"
            );
        }
        Ok(binding)
    };
    Ok(match turn {
        JobTurn::Absent
            if job.source == JobSource::Runtime
                && matches!(job.spec, SpecEvidence::Known { .. })
                && matches!(
                    job.execution,
                    ExecutionState::Dispatching { .. }
                        | ExecutionState::Unknown { binding: None, .. }
                ) =>
        {
            Inspection::RetryableInput {
                conversation: conversation.clone(),
                input_id,
            }
        }
        JobTurn::Absent => Inspection::Unknown {
            reason: "the Antigravity conversation has no turn for the job's accepted input".into(),
        },
        JobTurn::Running { turn_id } => Inspection::Running {
            binding: checked(turn_id)?,
        },
        JobTurn::Completed { .. }
            if provider
                .queue_has_pending_work(&conversation.thread_id)
                .await?
                || provider.active_turn_id(&conversation.thread_id).is_some() =>
        {
            Inspection::Pending {
                reason: "The Gemini conversation has queued work".into(),
            }
        }
        JobTurn::Completed { turn_id, reply } => Inspection::Finished {
            binding: Some(checked(turn_id)?),
            outcome: JobOutcome::Completed,
            result: ResultEvidence::Available {
                result: JobResult {
                    text: reply,
                    truncated: false,
                },
            },
        },
        JobTurn::Failed { turn_id, reason } => Inspection::Finished {
            binding: Some(checked(turn_id)?),
            outcome: JobOutcome::Failed {
                reason: reason.clone(),
            },
            result: ResultEvidence::Unavailable { reason },
        },
        JobTurn::Interrupted { turn_id, reason } => Inspection::Finished {
            binding: Some(checked(turn_id)?),
            outcome: JobOutcome::Stopped {
                effects: EffectEvidence::MayHaveRun,
            },
            result: ResultEvidence::Unavailable {
                reason: match reason {
                    Some(reason) => format!(
                        "{reason}. RemoteCoder never sends an accepted prompt again; Continue this job to resume the same Gemini session"
                    ),
                    None => "This Antigravity response was stopped before it finished".into(),
                },
            },
        },
    })
}

pub(super) async fn stop(gateway: &Gateway, job: &JobRecord) -> Result<()> {
    let (provider, conversation) = owner(gateway, job)?;
    provider
        .stop_job(&conversation.thread_id, &job.current_input_id())
        .await
        .map_err(|error| anyhow::anyhow!("{}", error.message))
}

fn owner<'a>(
    gateway: &Gateway,
    job: &'a JobRecord,
) -> Result<(Arc<Antigravity>, &'a ConversationIdentity)> {
    let conversation = job
        .execution
        .conversation()
        .context("job has no exact Antigravity conversation")?;
    ensure!(
        conversation.provider == Provider::Antigravity,
        "the conversation is not Antigravity"
    );
    let provider = gateway.job_antigravity()?;
    ensure!(
        gateway.agent_conversation(&conversation.thread_id)? == *conversation,
        "the exact Antigravity conversation home is not hosted by this gateway"
    );
    Ok((provider, conversation))
}
