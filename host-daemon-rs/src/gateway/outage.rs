use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{Mutex, Notify};

use super::Gateway;
use crate::agents::jobs::retry::{MAX_PROVIDER_RETRIES, retry_at_ms};
use crate::conversation_marks::{Change, Marks, SettlementState};
use crate::providers::claude::ParentMessage;
use crate::rpc::RpcError;
use crate::rpc::error::RpcCode;
use crate::storage::private_state;
use crate::turns::TurnKey;

const FILE_NAME: &str = "claude-outage-resumes.json";
const MAX_BYTES: u64 = 1024 * 1024;
const TICK: Duration = Duration::from_secs(1);
const NOTICE: &str = "Automated notice from RemoteCoder, the app the user runs this Claude Code session through; the user did not type it. Your last response was cut off because the model service was unreachable or overloaded, and RemoteCoder is now continuing the session. Inspect the session history and current workspace state first; a command may have finished without you seeing its result. Do not repeat side effects already completed; continue only the remaining work.";

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
enum Phase {
    Waiting {
        #[serde(rename = "resumeAtMs")]
        resume_at_ms: i64,
    },
    Dispatched,
    Resumed {
        #[serde(rename = "turnId")]
        turn_id: String,
    },
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct CutOff {
    failed_turn_id: String,
    failed_at_ms: i64,
    attempts: usize,
    phase: Phase,
}

impl CutOff {
    fn settled(&self, marks: &Marks, chat: &str) -> bool {
        marks
            .threads
            .get(chat)
            .and_then(|row| row.settlement)
            .is_some_and(|mark| {
                mark.state == SettlementState::Settled && self.failed_at_ms / 1000 <= mark.through
            })
    }
}

type Chats = HashMap<String, CutOff>;

pub(super) struct OutageResumes {
    path: Option<PathBuf>,
    chats: Mutex<Option<Chats>>,
    changed: Notify,
}

impl OutageResumes {
    pub(super) fn new(state: Option<&Path>) -> Self {
        Self {
            path: state.map(|state| state.join(FILE_NAME)),
            chats: Mutex::new(None),
            changed: Notify::new(),
        }
    }

    fn load(&self) -> Result<Chats> {
        let Some(path) = &self.path else {
            return Ok(Chats::new());
        };
        let Some(bytes) = private_state::read_bounded(path, MAX_BYTES)
            .map_err(|error| anyhow::anyhow!("cannot read {}: {error:?}", path.display()))?
        else {
            return Ok(Chats::new());
        };
        let mut chats: Chats = serde_json::from_slice(&bytes)
            .with_context(|| format!("cannot parse {}", path.display()))?;
        chats.retain(|_, cut_off| {
            if cut_off.phase == Phase::Dispatched {
                cut_off.phase = Phase::Waiting { resume_at_ms: 0 };
            }
            matches!(cut_off.phase, Phase::Waiting { .. })
        });
        Ok(chats)
    }

    async fn access<T>(&self, update: impl FnOnce(&mut Chats) -> T) -> Result<T> {
        let mut chats = self.chats.lock().await;
        if chats.is_none() {
            *chats = Some(self.load()?);
        }
        let chats = chats.as_mut().context("outage resumes were not loaded")?;
        let mut next = chats.clone();
        let result = update(&mut next);
        if next != *chats {
            if let Some(path) = &self.path {
                private_state::write_json(path, &next)?;
            }
            *chats = next;
            self.changed.notify_one();
        }
        Ok(result)
    }

    async fn failed(&self, turn: &TurnKey, now_ms: i64, jitter: u64) -> Result<()> {
        self.access(|chats| {
            let attempts = match chats.remove(turn.thread_id()) {
                Some(CutOff {
                    attempts,
                    phase: Phase::Resumed { turn_id },
                    ..
                }) if turn_id == turn.turn_id() => attempts,
                _ => 0,
            };
            schedule(chats, turn, now_ms, attempts, now_ms, jitter);
        })
        .await
    }

    pub(super) async fn cancel(&self, turn: &TurnKey) -> Result<bool> {
        self.access(|chats| {
            let pending = chats
                .get(turn.thread_id())
                .is_some_and(|cut_off| match &cut_off.phase {
                    Phase::Resumed { turn_id } => turn_id == turn.turn_id(),
                    _ => cut_off.failed_turn_id == turn.turn_id(),
                });
            if pending {
                chats.remove(turn.thread_id());
            }
            pending
        })
        .await
    }

    async fn started(&self, thread_id: &str, turn_id: &str) -> Result<()> {
        self.access(|chats| match chats.get_mut(thread_id) {
            Some(cut_off) if cut_off.phase == Phase::Dispatched => {
                cut_off.phase = Phase::Resumed {
                    turn_id: turn_id.to_owned(),
                };
            }
            _ => {
                chats.remove(thread_id);
            }
        })
        .await
    }

    async fn next_due(&self) -> Result<Option<(TurnKey, i64)>> {
        self.access(|chats| {
            chats
                .iter()
                .filter_map(|(thread, cut_off)| match cut_off.phase {
                    Phase::Waiting { resume_at_ms } => Some((
                        TurnKey::new(thread.clone(), cut_off.failed_turn_id.clone()),
                        resume_at_ms,
                    )),
                    _ => None,
                })
                .min_by_key(|(_, resume_at_ms)| *resume_at_ms)
        })
        .await
    }

    async fn dispatch(&self, turn: &TurnKey) -> Result<Option<i64>> {
        self.access(|chats| {
            chats
                .get_mut(turn.thread_id())
                .filter(|cut_off| {
                    cut_off.failed_turn_id == turn.turn_id()
                        && matches!(cut_off.phase, Phase::Waiting { .. })
                })
                .map(|cut_off| {
                    cut_off.attempts += 1;
                    cut_off.phase = Phase::Dispatched;
                    cut_off.failed_at_ms
                })
        })
        .await
    }

    async fn refused(&self, turn: &TurnKey, now_ms: i64, jitter: u64) -> Result<()> {
        self.access(|chats| {
            if let Some(cut_off) = chats.get(turn.thread_id())
                && cut_off.failed_turn_id == turn.turn_id()
                && cut_off.phase == Phase::Dispatched
            {
                let (failed_at_ms, attempts) = (cut_off.failed_at_ms, cut_off.attempts);
                chats.remove(turn.thread_id());
                schedule(chats, turn, failed_at_ms, attempts, now_ms, jitter);
            }
        })
        .await
    }
}

fn schedule(
    chats: &mut Chats,
    turn: &TurnKey,
    failed_at_ms: i64,
    attempts: usize,
    now_ms: i64,
    jitter: u64,
) {
    if attempts < MAX_PROVIDER_RETRIES {
        chats.insert(
            turn.thread_id().to_owned(),
            CutOff {
                failed_turn_id: turn.turn_id().to_owned(),
                failed_at_ms,
                attempts,
                phase: Phase::Waiting {
                    resume_at_ms: retry_at_ms(now_ms, attempts, jitter),
                },
            },
        );
    }
}

#[derive(Serialize)]
#[serde(tag = "outcome", content = "reason", rename_all = "camelCase")]
enum Resume {
    Sent,
    Later(String),
    Ended(String),
}

fn jitter() -> u64 {
    getrandom::u64().expect("operating system entropy")
}

impl Gateway {
    pub(super) async fn note_cut_off_turn(&self, turn: &TurnKey, failed_at_ms: i64) {
        self.journal.runtime(
            "outage_cut_off",
            json!({"threadId":turn.thread_id(),"turnId":turn.turn_id()}),
        );
        if let Err(error) = self
            .outage_resumes
            .failed(turn, failed_at_ms, jitter())
            .await
        {
            tracing::warn!(thread_id = turn.thread_id(), error = %format!("{error:#}"), "a chat cut off by an outage will not resume by itself");
        }
    }

    pub(super) async fn note_turn_boundary(&self, notification: &Value) {
        let (Some(thread), Some(turn)) = (
            notification["params"]["threadId"].as_str(),
            notification["params"]["turn"]["id"].as_str(),
        ) else {
            return;
        };
        let noted = match notification["method"].as_str() {
            Some("turn/started") => self.outage_resumes.started(thread, turn).await,
            Some("turn/completed") if notification["params"]["turn"]["status"] != "failed" => self
                .outage_resumes
                .cancel(&TurnKey::new(thread, turn))
                .await
                .map(|_| ()),
            _ => Ok(()),
        };
        if let Err(error) = noted {
            tracing::warn!(thread_id = thread, error = %format!("{error:#}"), "outage resumes could not be updated");
        }
    }

    pub(super) async fn update_marks(
        &self,
        changes: Vec<Change>,
        now: i64,
    ) -> Result<Option<Marks>> {
        let mut guards = Vec::new();
        let mut settled = std::collections::BTreeSet::new();
        for change in &changes {
            match change {
                Change::Settle { thread_id, .. } => settled.insert(thread_id.clone()),
                Change::Unsettle { thread_id, .. } => settled.remove(thread_id),
                _ => continue,
            };
        }
        for chat in &settled {
            guards.push(self.chats.lock(chat).await);
        }
        let delta = self.marks.update(changes, now).await?;
        if !settled.is_empty() {
            self.outage_resumes
                .access(|chats| {
                    chats.retain(|thread, cut_off| {
                        matches!(cut_off.phase, Phase::Resumed { .. })
                            || !settled.contains(&self.public_thread(thread))
                    });
                })
                .await?;
        }
        Ok(delta)
    }

    pub(crate) fn start_outage_driver(self: &Arc<Self>) -> Result<()> {
        let gateway = Arc::clone(self);
        let admitted =
            self.jobs
                .tasks
                .spawn_graceful("outage_resumes", move |shutdown| async move {
                    while !gateway.is_draining() {
                        let waiting = gateway.resume_next_chat().await.unwrap_or_else(|error| {
                        tracing::warn!(error = %format!("{error:#}"), "outage resumes are pending");
                        true
                    });
                        tokio::select! {
                            _ = shutdown.cancelled() => break,
                            _ = gateway.outage_resumes.changed.notified(), if !waiting => {}
                            _ = tokio::time::sleep(TICK), if waiting => {}
                        }
                    }
                    Ok(())
                });
        ensure!(admitted, "outage resume driver is already closed");
        Ok(())
    }

    async fn resume_next_chat(self: &Arc<Self>) -> Result<bool> {
        let Some((turn, resume_at_ms)) = self.outage_resumes.next_due().await? else {
            return Ok(false);
        };
        if crate::time::unix_millis() < resume_at_ms
            || !self.claude_recovery_complete().await?
            || !self
                .jobs
                .retry_release
                .admit(self.inference_reachable())
                .await
        {
            return Ok(true);
        }
        let _operation = self.jobs.operations.read().await;
        if self.is_draining() {
            return Ok(true);
        }
        let Some(failed_at_ms) = self.outage_resumes.dispatch(&turn).await? else {
            return Ok(true);
        };
        let outcome = self.resume_chat(&turn, failed_at_ms).await;
        self.journal.runtime(
            "outage_resume",
            json!({"threadId":turn.thread_id(),"turnId":turn.turn_id(),
                "resume":&outcome}),
        );
        match outcome {
            Resume::Sent => {}
            Resume::Later(_) => {
                self.outage_resumes
                    .refused(&turn, crate::time::unix_millis(), jitter())
                    .await?;
            }
            Resume::Ended(_) => {
                self.outage_resumes.cancel(&turn).await?;
            }
        }
        Ok(true)
    }

    async fn may_continue(&self, chat: &str, turn: &TurnKey) -> Result<bool> {
        let marks = self.marks.read(crate::time::unix_seconds() as i64).await?;
        let pending = self
            .outage_resumes
            .access(|chats| {
                chats.get(turn.thread_id()).is_some_and(|cut_off| {
                    cut_off.failed_turn_id == turn.turn_id()
                        && cut_off.phase == Phase::Dispatched
                        && !cut_off.settled(&marks, chat)
                })
            })
            .await?;
        if !pending || self.switched_chat(turn.thread_id()).is_none() {
            return Ok(pending);
        }
        let store = &self.chats.store;
        if store.holds_order(chat, None).await? || !store.can_resume_turn(turn).await? {
            return Ok(false);
        }
        for member in store.members(chat).await? {
            match self.member_activity(&member).await {
                super::chats::Activity::Idle => {}
                super::chats::Activity::Background if member.native == turn.thread_id() => {}
                _ => return Ok(false),
            }
        }
        Ok(true)
    }

    async fn resume_chat(self: &Arc<Self>, turn: &TurnKey, failed_at_ms: i64) -> Resume {
        let thread = turn.thread_id();
        self.external_activity.invalidate().await;
        match self
            .external_snapshot()
            .await
            .and_then(|snapshot| snapshot.client_owners(thread))
        {
            Ok(owners) if owners.is_empty() => {}
            Ok(_) => return Resume::Ended("the chat is open in another client".into()),
            Err(error) => return Resume::Later(format!("{error:#}")),
        }
        match self
            .claude_history
            .read_projection(thread, None, move |projection, _, _| {
                Ok(projection.prompted_since(failed_at_ms))
            })
            .await
        {
            Ok((false, _)) => {}
            Ok((true, _)) => return Resume::Ended("the chat has a newer prompt".into()),
            Err(error) => return Resume::Later(format!("{error:?}")),
        }
        let chat = self.public_thread(thread);
        let _guard = self.chats.lock(&chat).await;
        match self.may_continue(&chat, turn).await {
            Ok(true) => {}
            Ok(false) => return Resume::Ended("the retry was cancelled or superseded".into()),
            Err(error) => return Resume::Later(format!("{error:#}")),
        }
        let provider = match self.job_claude() {
            Ok(provider) => provider,
            Err(error) => return Resume::Later(format!("{error:#}")),
        };
        let message = ParentMessage {
            thread_id: thread.to_owned(),
            delivery_id: format!("outage:{}", turn.turn_id()),
            text: NOTICE.to_owned(),
        };
        match provider
            .continue_cut_off_turn(message, turn.turn_id())
            .await
        {
            Ok(receipt) if receipt["duplicate"] == true => {
                Resume::Ended("the notice was already delivered".into())
            }
            Ok(_) => Resume::Sent,
            Err(error) => {
                let error = RpcError::from(error);
                if error.code == RpcCode::ServerBusy
                    || error.code == RpcCode::Unavailable
                        && !matches!(
                            error.kind(),
                            Some("inputDeliveryUncertain" | "parentUnreachable")
                        )
                {
                    Resume::Later(error.message)
                } else {
                    Resume::Ended(error.message)
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::Ordering;

    use super::*;
    use crate::gateway::tests::claude_gateway;
    use crate::providers::claude::restart::test_support::{SESSION, StubClaude, THREAD};
    use crate::providers::claude::{ClaudeSelection, ClaudeTurnRequest, ClaudeUserInput};
    use crate::test_support::{ClaudeCliMode, TestGateway};

    impl StubClaude {
        pub(in crate::gateway) async fn wait_for_outage_to_end(&self) {
            let saved = self.state.join(FILE_NAME);
            crate::test_support::wait_until("the retry settled", move || {
                std::fs::read_to_string(&saved).is_ok_and(|value| value.trim() == "{}")
            })
            .await;
        }
    }

    fn turn(id: &str) -> TurnKey {
        TurnKey::new(THREAD, id)
    }

    #[tokio::test]
    async fn a_cut_off_chat_keeps_its_place_across_restart_until_its_budget_or_a_newer_turn_ends_it()
     {
        let directory = tempfile::tempdir().unwrap();
        let open = || OutageResumes::new(Some(directory.path()));
        let mut resumes = open();
        for attempt in 0..MAX_PROVIDER_RETRIES {
            let failed = turn(&format!("turn-{attempt}"));
            resumes.failed(&failed, 0, 0).await.unwrap();
            resumes = open();
            assert_eq!(resumes.next_due().await.unwrap().unwrap().0, failed);
            assert_eq!(resumes.dispatch(&failed).await.unwrap(), Some(0));
            assert_eq!(resumes.dispatch(&failed).await.unwrap(), None);
            assert_eq!(open().next_due().await.unwrap().unwrap(), (failed, 0));
            resumes
                .started(THREAD, &format!("turn-{}", attempt + 1))
                .await
                .unwrap();
            assert_eq!(open().next_due().await.unwrap(), None);
        }
        resumes.failed(&turn("turn-5"), 0, 0).await.unwrap();
        assert_eq!(resumes.next_due().await.unwrap(), None);

        resumes.failed(&turn("later"), 0, 0).await.unwrap();
        assert!(resumes.next_due().await.unwrap().is_some());
        resumes.started(THREAD, "typed by the user").await.unwrap();
        assert_eq!(resumes.next_due().await.unwrap(), None);

        resumes.failed(&turn("stopped"), 0, 0).await.unwrap();
        assert!(!resumes.cancel(&turn("later")).await.unwrap());
        assert!(resumes.cancel(&turn("stopped")).await.unwrap());
        assert_eq!(open().next_due().await.unwrap(), None);
    }

    const ASKED: &str = "5f0c6a52-6f0e-4a53-9d0b-3c1f0f7f2a11";

    #[tokio::test]
    async fn a_chat_cut_off_by_an_outage_continues_once_by_itself() {
        let received = inputs_after_an_outage(None).await;
        assert_eq!(received.len(), 2);
        assert!(
            received[1]
                .to_string()
                .contains("Automated notice from RemoteCoder")
        );
        assert!(!received[1].to_string().contains("Deploy the site"));
    }

    #[tokio::test]
    async fn a_cut_off_chat_with_a_newer_terminal_prompt_is_left_alone() {
        let prompt = json!({"type":"user","uuid":"typed-in-a-terminal","sessionId":SESSION,
            "timestamp":"2100-01-01T00:00:00Z","message":{"role":"user","content":"Never mind"}});
        assert_eq!(inputs_after_an_outage(Some(prompt)).await.len(), 1);
    }

    #[tokio::test]
    async fn settling_a_cut_off_chat_keeps_it_from_continuing() {
        let gateway = TestGateway::new();
        let resumes = &gateway.outage_resumes;
        resumes.failed(&turn("failed"), 2_500, 0).await.unwrap();
        for (op, through, waiting) in [("markRead", 2, true), ("settle", 1, false)] {
            gateway
                .marks_rpc(
                    "conversation/marks/update",
                    json!({"changes":[{"op":op,"threadId":THREAD,"through":through}]}),
                    false,
                )
                .await
                .unwrap();
            assert_eq!(resumes.next_due().await.unwrap().is_some(), waiting, "{op}");
        }
        gateway.stop().await.unwrap();
    }

    #[tokio::test]
    async fn stop_during_outage_checks_blocks_both_the_notice_and_child_results() {
        let stub = StubClaude::with_mode(ClaudeCliMode::Outage);
        let (gateway, _, _ingress) = claude_gateway(&stub);
        let failed = cut_off(&gateway, &stub).await;
        let resumes = &gateway.outage_resumes;
        let at = resumes.dispatch(&failed).await.unwrap().unwrap();
        gateway
            .stop_claude_turn(THREAD, failed.turn_id())
            .await
            .unwrap();
        let outcome = gateway.resume_chat(&failed, at).await;
        let parent = gateway.agent_conversation(THREAD).unwrap();
        let result = gateway
            .deliver_job_input(&parent, "child-result", "Work completed", None)
            .await
            .unwrap();
        gateway.stop().await.unwrap();
        assert!(matches!(outcome, Resume::Ended(_)));
        assert_eq!(result["deliveryState"]["kind"], "failed", "{result}");
        assert_eq!(stub.log("received.jsonl").len(), 1);
    }

    #[tokio::test]
    async fn settle_during_outage_checks_cancels_the_notice() {
        let stub = StubClaude::with_mode(ClaudeCliMode::Outage);
        let (gateway, _, _ingress) = claude_gateway(&stub);
        let failed = cut_off(&gateway, &stub).await;
        let resumes = &gateway.outage_resumes;
        let at = resumes.dispatch(&failed).await.unwrap().unwrap();
        gateway
            .marks_rpc(
                "conversation/marks/update",
                json!({"changes":[{"op":"settle","threadId":THREAD,"through":at / 1000 - 1}]}),
                false,
            )
            .await
            .unwrap();
        let outcome = gateway.resume_chat(&failed, at).await;
        gateway.stop().await.unwrap();
        assert!(matches!(outcome, Resume::Ended(_)));
        assert_eq!(stub.log("received.jsonl").len(), 1);
    }

    async fn cut_off(gateway: &Arc<Gateway>, stub: &StubClaude) -> TurnKey {
        let asked = json!({"type":"user","uuid":ASKED,"sessionId":SESSION,
            "timestamp":"2026-09-28T10:00:00Z","message":{"role":"user","content":"Deploy the site"}});
        stub.write_history(SESSION, &format!("{asked}\n"));
        let agent = gateway.job_claude().unwrap();
        let mut input = ClaudeUserInput::text("Deploy the site");
        input.client_id = Some(ASKED.into());
        let turn_id = agent
            .start_turn(ClaudeTurnRequest {
                claude_account: None,
                thread_id: THREAD.into(),
                session_uuid: SESSION.into(),
                first_turn: false,
                input,
                selection: ClaudeSelection {
                    model: "opus".into(),
                    effort: None,
                    fast: false,
                },
                cwd: stub.cwd.clone(),
            })
            .await
            .unwrap();
        gateway.outage_resumes.changed.notified().await;
        turn(&turn_id)
    }

    async fn inputs_after_an_outage(newer_record: Option<Value>) -> Vec<Value> {
        let stub = StubClaude::with_mode(ClaudeCliMode::Outage);
        let (gateway, _, ingress) = claude_gateway(&stub);
        gateway.claude_recovery_ready.store(true, Ordering::Release);
        let failed = cut_off(&gateway, &stub).await;
        gateway.start_outage_driver().unwrap();
        if let Some(record) = newer_record {
            let asked = std::fs::read_to_string(stub.history(SESSION)).unwrap();
            stub.write_history(SESSION, &format!("{asked}{record}\n"));
        } else {
            stub.wait_for_log("received.jsonl", 2).await;
        }
        stub.wait_for_outage_to_end().await;
        let (turns, _) = gateway
            .claude_history
            .read_projection(THREAD, None, |projection, file, _| {
                projection.thread_turns(file, 1 << 20)
            })
            .await
            .unwrap();
        let failed = turns
            .iter()
            .find(|turn| turn["id"] == failed.turn_id())
            .unwrap();
        let error = failed["error"]["message"].as_str().unwrap();
        assert!(error.contains("API Error: 530"), "{error}");
        assert!(error.contains("continue this chat by itself"), "{error}");
        let received = stub.log("received.jsonl");
        gateway.stop().await.unwrap();
        ingress.await.unwrap();
        received
    }
}
