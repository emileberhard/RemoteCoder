use std::path::Path;
use std::sync::Arc;

use super::super::store::{MAX_CWD_BYTES, MAX_TITLE_BYTES, StepKind, ThreadRecord, TurnStatus};
use super::super::{THREAD_PREFIX, bounded_prefix, valid_thread_id};
use super::{Antigravity, Refusal, SessionContext, TurnRequest, validate_text};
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
        let JobTurn::Running { turn_id } = self.inspect_job(thread_id, input_id).await? else {
            return Ok(());
        };
        if let Err(error) = self.interrupt(thread_id, &turn_id).await
            && matches!(
                self.inspect_job(thread_id, input_id).await?,
                JobTurn::Running { .. }
            )
        {
            return Err(error);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use std::path::Path;
    use std::time::Duration;

    use super::*;
    use crate::providers::antigravity::tests::fake_agent;
    use crate::providers::antigravity::{AntigravityEvent, AntigravitySettings};

    async fn started(
        root: &Path,
    ) -> (
        Arc<Antigravity>,
        tokio::sync::mpsc::Receiver<AntigravityEvent>,
    ) {
        let (events, receiver) = tokio::sync::mpsc::channel(1024);
        let provider = Antigravity::start(
            AntigravitySettings::for_test(&fake_agent(root, "normal"), root),
            events,
            crate::agents::mcp::McpTokens::default(),
            None,
            None,
            None,
        )
        .await
        .unwrap();
        tokio::time::timeout(Duration::from_secs(60), async {
            while provider.health()["status"] == "unknown" {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("discovery did not finish");
        (provider, receiver)
    }

    async fn until(
        events: &mut tokio::sync::mpsc::Receiver<AntigravityEvent>,
        wanted: impl Fn(&serde_json::Value) -> bool,
    ) {
        tokio::time::timeout(Duration::from_secs(20), async {
            loop {
                if let Some(AntigravityEvent::Notification(message)) = events.recv().await
                    && wanted(&message)
                {
                    return;
                }
            }
        })
        .await
        .expect("the expected notification did not arrive");
    }

    #[tokio::test]
    async fn a_job_turn_stays_running_until_its_ending_is_saved() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        let (provider, mut events) = started(&root).await;
        let thread = Antigravity::job_thread_id("agent-antigravity-held");
        assert!(
            provider
                .open_job_thread(&thread, &root, None, "gemini-4-neon", None, None)
                .await
                .is_ok()
        );
        assert!(
            provider
                .dispatch_job(
                    &thread,
                    "input-1",
                    "held",
                    ("gemini-4-neon", None),
                    SessionContext::default(),
                    root.join("caller.sock")
                )
                .await
                .is_ok()
        );
        until(&mut events, |message| {
            message["method"] == "item/agentMessage/delta" && message["params"]["delta"] == "Done."
        })
        .await;

        let (locked, release) = (std::sync::mpsc::channel(), std::sync::mpsc::channel::<()>());
        let store = Arc::clone(&provider.store);
        let holder = std::thread::spawn(move || {
            let _held = store.hold_publications_for_test();
            locked.0.send(()).unwrap();
            let _ = release.1.recv();
        });
        locked.1.recv().unwrap();
        std::fs::write(root.join("release"), "").unwrap();
        tokio::time::timeout(Duration::from_secs(20), async {
            while !provider.store.ending_reached_for_test(&thread, "input-1") {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("the turn's ending never reached the store");
        assert!(
            matches!(
                provider.inspect_job(&thread, "input-1").await,
                Ok(JobTurn::Running { .. })
            ),
            "the job read an ending that was not saved yet"
        );

        release.0.send(()).unwrap();
        holder.join().unwrap();
        until(&mut events, |message| message["method"] == "turn/completed").await;
        assert!(matches!(
            provider.inspect_job(&thread, "input-1").await,
            Ok(JobTurn::Completed { reply, .. }) if reply.ends_with("Done.")
        ));
        provider.shutdown().await;
    }

    #[tokio::test]
    async fn a_job_whose_ending_cannot_be_saved_reads_failed() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        let (provider, mut events) = started(&root).await;
        let thread = Antigravity::job_thread_id("agent-antigravity-unsaved");
        assert!(
            provider
                .open_job_thread(&thread, &root, None, "gemini-4-neon", None, None)
                .await
                .is_ok()
        );
        assert!(
            provider
                .dispatch_job(
                    &thread,
                    "input-1",
                    "held",
                    ("gemini-4-neon", None),
                    SessionContext::default(),
                    root.join("caller.sock")
                )
                .await
                .is_ok()
        );
        until(&mut events, |message| {
            message["method"] == "item/agentMessage/delta" && message["params"]["delta"] == "Done."
        })
        .await;

        provider.store.fill_for_test(0, 1 << 30);
        std::fs::write(root.join("release"), "").unwrap();
        until(&mut events, |message| message["method"] == "turn/completed").await;
        let turn = provider.inspect_job(&thread, "input-1").await;
        assert!(matches!(
            turn,
            Ok(JobTurn::Failed { reason, .. }) if reason.contains("could not save how this response ended")
        ));
        provider.shutdown().await;
    }

    #[tokio::test]
    async fn a_full_store_refuses_job_conversations_and_prompts_for_good() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        let (provider, _events) = started(&root).await;
        let first = Antigravity::job_thread_id("agent-antigravity-first");
        let second = Antigravity::job_thread_id("agent-antigravity-second");
        assert!(
            provider
                .open_job_thread(&first, &root, None, "gemini-4-neon", None, None)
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
                .open_job_thread(&second, &root, None, "gemini-4-neon", None, None)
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
