use std::path::Path;
use std::sync::Arc;

use super::super::store::{MAX_CWD_BYTES, MAX_TITLE_BYTES, StepKind, ThreadRecord, TurnStatus};
use super::super::{THREAD_PREFIX, bounded_prefix, valid_thread_id};
use super::{Antigravity, Refusal, SessionContext, Slot, TurnRequest, validate_text};
use crate::agents::jobs::model::DeliveryState;
use crate::providers::queued_messages::{QueueAddError, QueueWriteUncertain};
use crate::rpc::RpcError;
use crate::rpc::error::RpcCode;
use serde_json::json;

pub(crate) enum JobRefusal {
    Retry(String),
    Final(String),
}

impl From<Refusal> for JobRefusal {
    fn from(refusal: Refusal) -> Self {
        match refusal {
            Refusal::Retry(error) => Self::Retry(error.message),
            Refusal::Final(error) => Self::Final(error.message),
        }
    }
}

fn classify(error: RpcError) -> JobRefusal {
    match error.code {
        RpcCode::Unavailable => JobRefusal::Retry(error.message),
        _ => JobRefusal::Final(error.message),
    }
}

pub(crate) enum JobTurn {
    Absent,
    Running {
        turn_id: String,
    },
    Completed {
        turn_id: String,
        reply: String,
    },
    Failed {
        turn_id: String,
        reason: String,
    },
    Interrupted {
        turn_id: String,
        reason: Option<String>,
    },
}

impl Antigravity {
    pub(crate) fn home(&self) -> &Path {
        &self.settings.state_dir
    }

    pub(crate) fn job_thread_id(job_id: &str) -> String {
        format!(
            "{THREAD_PREFIX}{}",
            crate::ids::hash_uuid("remotecoder-antigravity-job-thread", &[job_id])
        )
    }

    pub(crate) async fn validate_job(
        &self,
        prompt: &str,
        model: &str,
        effort: Option<&str>,
        route: Option<&str>,
    ) -> Result<(), RpcError> {
        self.refuse_when_closing()?;
        let (model, route) = tokio::join!(self.validate_model(model), self.validate_route(route));
        model?;
        route?;
        if let Some(effort) = effort {
            self.validate_effort(effort)?;
        }
        validate_text(prompt)
    }

    pub(crate) async fn open_job_thread(
        &self,
        thread_id: &str,
        cwd: &Path,
        title: Option<&str>,
        model: &str,
        effort: Option<&str>,
        route: Option<&str>,
    ) -> Result<(), JobRefusal> {
        self.refuse_when_closing().map_err(classify)?;
        if !valid_thread_id(thread_id) {
            return Err(JobRefusal::Final(format!(
                "{thread_id} is not an Antigravity conversation identity"
            )));
        }
        if self.store.contains(thread_id) {
            return Ok(());
        }
        let cwd = cwd
            .to_str()
            .filter(|cwd| cwd.len() <= MAX_CWD_BYTES)
            .ok_or_else(|| {
                JobRefusal::Final("the job's working directory is not a short UTF-8 path".into())
            })?
            .to_owned();
        let effort = match effort {
            Some(effort) => self.validate_effort(effort).map_err(classify)?,
            None => self.default_effort(),
        };
        let running = self
            .active
            .lock()
            .expect("Antigravity turns poisoned")
            .len();
        self.store
            .admit_thread(running)
            .map_err(|message| JobRefusal::Final(message.to_owned()))?;
        let mut record = ThreadRecord::new(
            thread_id.to_owned(),
            model.to_owned(),
            effort,
            cwd,
            crate::time::unix_millis().div_euclid(1000),
        );
        if let Some(title) = title.map(str::trim).filter(|title| !title.is_empty()) {
            record.title = Some(bounded_prefix(title, MAX_TITLE_BYTES).to_owned());
            record.renamed = true;
        }
        record.route = route.map(str::to_owned);
        self.persist(record).await.map_err(classify)?;
        Ok(())
    }

    pub(crate) async fn dispatch_job(
        self: &Arc<Self>,
        thread_id: &str,
        input_id: &str,
        prompt: &str,
        selection: (&str, Option<&str>),
        session_context: SessionContext,
        coordination_socket: std::path::PathBuf,
    ) -> Result<String, JobRefusal> {
        match self
            .inspect_job(thread_id, input_id)
            .await
            .map_err(|error| JobRefusal::Retry(error.message))?
        {
            JobTurn::Absent => {}
            JobTurn::Running { turn_id }
            | JobTurn::Completed { turn_id, .. }
            | JobTurn::Failed { turn_id, .. }
            | JobTurn::Interrupted { turn_id, .. } => return Ok(turn_id),
        }
        validate_text(prompt).map_err(|error| JobRefusal::Final(error.message))?;
        let (model, effort) = selection;
        let request = TurnRequest {
            kind: super::TurnKind::User,
            thread_id: thread_id.to_owned(),
            text: prompt.to_owned(),
            image_count: 0,
            prompt: vec![json!({"type": "text", "text": prompt})],
            dictations: None,
            session_context,
            coordination_socket: Some(coordination_socket),
            client_id: Some(input_id.to_owned()),
            model: Some(model.to_owned()),
            effort: effort.map(str::to_owned),
        };
        Ok(self.begin_turn(request, None, |_, _| {}).await?.id)
    }

    pub(crate) async fn inspect_job(
        &self,
        thread_id: &str,
        input_id: &str,
    ) -> Result<JobTurn, RpcError> {
        let record = self.snapshot(thread_id).await?;
        let Some(turn) = record
            .turns
            .iter()
            .find(|turn| turn.client_id.as_deref() == Some(input_id))
        else {
            return Ok(JobTurn::Absent);
        };
        let turn_id = turn.id.clone();
        Ok(match turn.status {
            TurnStatus::InProgress => JobTurn::Running { turn_id },
            TurnStatus::Completed => JobTurn::Completed {
                turn_id,
                reply: turn.reply.clone(),
            },
            TurnStatus::Failed => JobTurn::Failed {
                turn_id,
                reason: turn
                    .error
                    .clone()
                    .unwrap_or_else(|| "Gemini's response failed".to_owned()),
            },
            TurnStatus::Interrupted => JobTurn::Interrupted {
                turn_id,
                reason: turn.error.clone(),
            },
        })
    }

    pub(crate) async fn deliver_input(
        &self,
        thread_id: &str,
        expected_turn: Option<&str>,
        delivery_id: &str,
        text: &str,
    ) -> Result<DeliveryState, RpcError> {
        let saved = self.snapshot(thread_id).await?;
        for turn in saved.turns.iter().rev() {
            if turn.client_id.as_deref() == Some(delivery_id) {
                return Ok(if expected_turn.is_none() && turn.input == text {
                    DeliveryState::Recorded {
                        receipt: format!("antigravity:{thread_id}/{} input={delivery_id}", turn.id),
                    }
                } else {
                    DeliveryState::Blocked {
                        reason: "the delivery identity already names a different input or turn"
                            .into(),
                    }
                });
            }
            if let Some(step) = turn.steps.iter().find(|step| {
                matches!(&step.kind, StepKind::Steer { client_id: Some(id), .. } if id == delivery_id)
            }) {
                return Ok(match &step.kind {
                    StepKind::Steer { input, .. }
                        if input == text && expected_turn.is_none_or(|id| id == turn.id) =>
                    {
                        DeliveryState::Recorded {
                            receipt: format!("antigravity:{thread_id}/{} item={}", turn.id, step.id),
                        }
                    }
                    _ => DeliveryState::Blocked {
                        reason: "the delivery identity already names a different input or turn".into(),
                    },
                });
            }
        }

        let running = self.active_turn_id(thread_id);
        if expected_turn.is_none() && running.is_none() {
            return Ok(self.queue_delivery(thread_id, delivery_id, text).await);
        }
        let Some(turn_id) = running.filter(|turn| expected_turn.is_none_or(|id| id == turn)) else {
            return Ok(DeliveryState::Blocked {
                reason:
                    "the target Antigravity response is no longer running; input was not submitted"
                        .into(),
            });
        };
        let request = TurnRequest::from_params(&json!({
            "threadId": thread_id,
            "clientUserMessageId": delivery_id,
            "input": [{"type":"text", "text":text}],
        }))?;
        Ok(match self.steer(&turn_id, request).await {
            Ok(_) => DeliveryState::Accepted {
                receipt: format!("antigravity:{thread_id}/{turn_id} input={delivery_id}"),
            },
            Err(error) if error.kind() == Some("inputDeliveryUncertain") => {
                DeliveryState::Uncertain {
                    reason: error.message,
                }
            }
            Err(error) => DeliveryState::Blocked {
                reason: error.message,
            },
        })
    }

    async fn queue_delivery(
        &self,
        thread_id: &str,
        delivery_id: &str,
        text: &str,
    ) -> DeliveryState {
        if !self.serves_queue() {
            return DeliveryState::Blocked {
                reason:
                    "this Antigravity conversation cannot queue input yet; input was not submitted"
                        .into(),
            };
        }
        match self
            .queue_add(
                thread_id,
                delivery_id,
                json!([{"type":"text", "text":text}]),
            )
            .await
        {
            Ok(_) => DeliveryState::Accepted {
                receipt: format!("antigravity:{thread_id} input={delivery_id} queued=true"),
            },
            Err(QueueAddError::Started) => DeliveryState::Recorded {
                receipt: format!("antigravity:{thread_id} input={delivery_id}"),
            },
            Err(QueueAddError::Conflict) => DeliveryState::Blocked {
                reason: "a different message is already queued with this delivery identity".into(),
            },
            Err(QueueAddError::Invalid(reason)) => DeliveryState::Blocked { reason },
            Err(QueueAddError::Failed(error)) if error.is::<QueueWriteUncertain>() => {
                DeliveryState::Uncertain {
                    reason: format!("{error:#}"),
                }
            }
            Err(QueueAddError::Failed(error)) => DeliveryState::Blocked {
                reason: format!("{error:#}"),
            },
        }
    }

    pub(crate) async fn stop_job(&self, thread_id: &str, input_id: &str) -> Result<(), RpcError> {
        if let JobTurn::Running { turn_id } = self.inspect_job(thread_id, input_id).await?
            && let Err(error) = self.interrupt(thread_id, &turn_id).await
            && matches!(
                self.inspect_job(thread_id, input_id).await?,
                JobTurn::Running { .. }
            )
        {
            return Err(error);
        }
        self.settle_stopped_job(thread_id, input_id).await
    }

    async fn settle_stopped_job(&self, thread_id: &str, input_id: &str) -> Result<(), RpcError> {
        let _admission = self.admission.lock().await;
        let mut record = self.load(thread_id).await?;
        let Some(turn) = record.turns.iter_mut().find(|turn| {
            turn.client_id.as_deref() == Some(input_id) && turn.status == TurnStatus::InProgress
        }) else {
            return Ok(());
        };
        let running = matches!(
            self.active.lock().expect("Antigravity turns poisoned").get(thread_id),
            Some(Slot::Running(active)) if active.turn_id == turn.id
        );
        if running {
            return Err(RpcError::new(
                RpcCode::Unavailable,
                "Antigravity has not ended the stopped response yet",
            ));
        }
        turn.restart = None;
        turn.status = TurnStatus::Interrupted;
        turn.completed_at_ms = Some(crate::time::unix_millis());
        self.persist(record).await.map(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::antigravity::tests::{Harness, wait_for_delta};

    #[tokio::test]
    async fn a_job_turn_stays_running_until_its_slot_retires() {
        let mut harness = Harness::start("normal").await;
        let provider = Arc::clone(&harness.provider);
        let thread = Antigravity::job_thread_id("agent-antigravity-held");
        assert!(
            provider
                .open_job_thread(&thread, &harness.root, None, "gemini-4-neon", None, None)
                .await
                .is_ok()
        );
        let Ok(turn) = provider
            .dispatch_job(
                &thread,
                "input-1",
                "held",
                ("gemini-4-neon", None),
                SessionContext::default(),
                harness.root.join("caller.sock"),
            )
            .await
        else {
            panic!("the job prompt was refused");
        };
        wait_for_delta(&mut harness, &turn).await;
        let held = provider.admission.lock().await;
        std::fs::write(harness.root.join("release"), "").unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(20), async {
            while provider.load(&thread).await.unwrap().turns[0].status == TurnStatus::InProgress {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("the turn's ending was never saved");
        assert!(matches!(
            provider.inspect_job(&thread, "input-1").await,
            Ok(JobTurn::Running { .. })
        ));
        drop(held);
        harness.until_completed().await;
        assert!(matches!(
            provider.inspect_job(&thread, "input-1").await,
            Ok(JobTurn::Completed { .. })
        ));
        provider.shutdown().await;
    }

    #[tokio::test]
    async fn a_job_whose_ending_cannot_be_saved_reads_failed_and_stays_unstopped() {
        let mut harness = Harness::start("normal").await;
        let provider = Arc::clone(&harness.provider);
        let thread = Antigravity::job_thread_id("agent-antigravity-unsaved");
        assert!(
            provider
                .open_job_thread(&thread, &harness.root, None, "gemini-4-neon", None, None)
                .await
                .is_ok()
        );
        let Ok(turn) = provider
            .dispatch_job(
                &thread,
                "input-1",
                "held",
                ("gemini-4-neon", None),
                SessionContext::default(),
                harness.root.join("caller.sock"),
            )
            .await
        else {
            panic!("the job prompt was refused");
        };
        wait_for_delta(&mut harness, &turn).await;

        provider.store.fill_for_test(0, 1 << 30);
        std::fs::write(harness.root.join("release"), "").unwrap();
        let ended = harness.until_completed().await.pop().unwrap();
        assert_eq!(ended["params"]["turn"]["status"], "failed");
        assert!(
            ended["params"]["turn"]["error"]
                .to_string()
                .contains("could not save how this response ended")
        );
        assert!(matches!(
            provider.inspect_job(&thread, "input-1").await,
            Ok(JobTurn::Failed { reason, .. }) if reason.contains("could not save how this response ended")
        ));
        let read = provider
            .read_thread(&json!({"threadId": thread, "includeTurns": true}))
            .await
            .unwrap();
        assert_eq!(read["thread"]["turns"][0]["status"], "failed");
        assert!(provider.stop_job(&thread, "input-1").await.is_err());

        provider.store.fill_for_test(0, 0);
        provider.stop_job(&thread, "input-1").await.unwrap();
        let saved = provider.load(&thread).await.unwrap();
        assert_eq!(saved.turns[0].status, TurnStatus::Interrupted);
        assert!(saved.turns[0].completed_at_ms.is_some());
        provider.shutdown().await;
    }

    #[tokio::test]
    async fn a_full_store_refuses_job_conversations_and_prompts_for_good() {
        let Harness { root, provider, .. } = &Harness::start("normal").await;
        let first = Antigravity::job_thread_id("agent-antigravity-first");
        let second = Antigravity::job_thread_id("agent-antigravity-second");
        assert!(
            provider
                .open_job_thread(&first, root, None, "gemini-4-neon", None, None)
                .await
                .is_ok()
        );

        provider.store.fill_for_test(0, 1 << 30);
        assert!(matches!(
            provider
                .dispatch_job(
                    &first,
                    "input-1",
                    "pong",
                    ("gemini-4-neon", None),
                    SessionContext::default(),
                    root.join("caller.sock")
                )
                .await,
            Err(JobRefusal::Final(_))
        ));
        assert!(matches!(
            provider
                .open_job_thread(&second, root, None, "gemini-4-neon", None, None)
                .await,
            Err(JobRefusal::Final(_))
        ));
        assert!(matches!(
            provider.inspect_job(&first, "input-1").await,
            Ok(JobTurn::Absent)
        ));
        let log = std::fs::read_to_string(root.join("acp.log")).unwrap_or_default();
        assert!(!log.contains("session/prompt"));
        provider.shutdown().await;
    }
}
