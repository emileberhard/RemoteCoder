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
use crate::conversation_marks::Change;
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

    async fn completed(&self, turn: &TurnKey) -> Result<()> {
        self.access(|chats| {
            if chats.get(turn.thread_id()).is_some_and(|cut_off| {
                matches!(&cut_off.phase, Phase::Resumed { turn_id } if turn_id == turn.turn_id())
            }) {
                chats.remove(turn.thread_id());
            }
        })
        .await
    }

    async fn cancel(&self, turn: &TurnKey) -> Result<bool> {
        self.access(|chats| {
            let waiting = chats.get(turn.thread_id()).is_some_and(|cut_off| {
                cut_off.failed_turn_id == turn.turn_id()
                    && matches!(cut_off.phase, Phase::Waiting { .. })
            });
            if waiting {
                chats.remove(turn.thread_id());
            }
            waiting
        })
        .await
    }

    async fn abandon(&self, threads: &[&str]) -> Result<()> {
        self.access(|chats| chats.retain(|thread, _| !threads.contains(&thread.as_str())))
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

    async fn forget(&self, turn: &TurnKey) -> Result<()> {
        self.access(|chats| {
            if chats
                .get(turn.thread_id())
                .is_some_and(|cut_off| cut_off.failed_turn_id == turn.turn_id())
            {
                chats.remove(turn.thread_id());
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
    pub(super) async fn note_cut_off_turn(&self, turn: &TurnKey) {
        self.journal.runtime(
            "outage_cut_off",
            json!({"threadId":turn.thread_id(),"turnId":turn.turn_id()}),
        );
        if let Err(error) = self
            .outage_resumes
            .failed(turn, crate::time::unix_millis(), jitter())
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
            Some("turn/completed") if notification["params"]["turn"]["status"] != "failed" => {
                self.outage_resumes
                    .completed(&TurnKey::new(thread, turn))
                    .await
            }
            _ => Ok(()),
        };
        if let Err(error) = noted {
            tracing::warn!(thread_id = thread, error = %format!("{error:#}"), "outage resumes could not be updated");
        }
    }

    pub(super) async fn note_settled_chats(&self, changes: &[Change]) {
        let settled: Vec<&str> = changes
            .iter()
            .filter_map(|change| match change {
                Change::Settle { thread_id, .. } => Some(thread_id.as_str()),
                _ => None,
            })
            .collect();
        if settled.is_empty() {
            return;
        }
        if let Err(error) = self.outage_resumes.abandon(&settled).await {
            tracing::warn!(error = %format!("{error:#}"), "settled chats may still resume after an outage");
        }
    }

    pub(super) async fn cancel_outage_resume(&self, turn: &TurnKey) -> Result<bool, RpcError> {
        self.outage_resumes
            .cancel(turn)
            .await
            .map_err(|error| RpcError::new(RpcCode::Internal, format!("{error:#}")))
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
            Resume::Ended(_) => self.outage_resumes.forget(&turn).await?,
        }
        Ok(true)
    }

    async fn resume_chat(self: &Arc<Self>, turn: &TurnKey, failed_at_ms: i64) -> Resume {
        let thread = turn.thread_id();
        if self.switched_chat(thread).is_some() {
            return Resume::Ended("the chat moved to another provider".into());
        }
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
    use crate::providers::claude::restart::test_support::{SESSION, StubClaude, THREAD};
    use crate::providers::claude::{
        ClaudeSelection, ClaudeSupervisor, ClaudeTurnRequest, ClaudeUserInput,
    };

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
        let stub = StubClaude::new();
        let gateway = Gateway::with_turn_state(
            Arc::new(
                crate::providers::codex::daemon::CodexAppServer::new_for_test_socket(
                    stub.state.join("codex"),
                ),
            ),
            stub.settings.clone(),
            crate::observability::journal::Journal::disabled(),
            Some(stub.turn_state_path()),
        );
        let resumes = &gateway.outage_resumes;
        resumes.failed(&turn("failed"), 0, 0).await.unwrap();
        for (op, waiting) in [("markRead", true), ("settle", false)] {
            gateway
                .marks_rpc(
                    "conversation/marks/update",
                    json!({"changes":[{"op":op,"threadId":THREAD,"through":1}]}),
                    false,
                )
                .await
                .unwrap();
            assert_eq!(resumes.next_due().await.unwrap().is_some(), waiting, "{op}");
        }
        gateway.stop().await.unwrap();
    }

    async fn inputs_after_an_outage(newer_record: Option<Value>) -> Vec<Value> {
        let stub = StubClaude::new();
        let asked = json!({"type":"user","uuid":ASKED,"sessionId":SESSION,
            "timestamp":"2026-09-28T10:00:00Z","message":{"role":"user","content":"Deploy the site"}});
        stub.write_history(SESSION, &format!("{asked}\n"));
        let state = serde_json::to_string(&stub.state.to_string_lossy()).unwrap();
        std::fs::write(
            &stub.settings.claude_path,
            format!(
                r#"#!/usr/bin/python3
import json, sys
from pathlib import Path
state = Path({state})
def emit(value):
    print(json.dumps(value), flush=True)
args = sys.argv[1:]
session = args[args.index('--resume') + 1]
emit({{'type':'system','subtype':'init','session_id':session,'apiKeySource':'none','fast_mode_state':'off','permissionMode':'bypassPermissions'}})
for line in sys.stdin:
    frame = json.loads(line)
    if frame.get('type') != 'user':
        continue
    with (state / 'received.jsonl').open('a') as output:
        output.write(line)
    emit(frame)
    up = (state / 'cut-off').exists()
    (state / 'cut-off').touch()
    emit({{'type':'result','session_id':session,'is_error':not up,'subtype':'success','num_turns':1,
        'api_error_status':None if up else 530,'terminal_reason':'completed' if up else 'api_error',
        'result':'done' if up else 'API Error: 530'}})
"#
            ),
        )
        .unwrap();
        let gateway = Gateway::with_turn_state(
            Arc::new(
                crate::providers::codex::daemon::CodexAppServer::new_for_test_socket(
                    stub.state.join("codex"),
                ),
            ),
            stub.settings.clone(),
            crate::observability::journal::Journal::disabled(),
            Some(stub.turn_state_path()),
        );
        let (sender, events) = tokio::sync::mpsc::channel(256);
        let agent = ClaudeSupervisor::new(
            stub.settings.clone(),
            sender,
            crate::observability::journal::Journal::disabled(),
            crate::agents::mcp::McpTokens::default(),
        );
        gateway.set_claude_agent(Arc::clone(&agent));
        gateway.claude_recovery_ready.store(true, Ordering::Release);
        let owner = Arc::clone(&gateway);
        let ingress = tokio::spawn(async move { owner.claude_notification_loop(events).await });
        gateway.start_outage_driver().unwrap();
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
        stub.wait_for_log("received.jsonl", 1).await;
        let saved = stub.turn_state_path().with_file_name(FILE_NAME);
        crate::test_support::wait_until("the cut-off chat was saved", move || {
            std::fs::read_to_string(&saved).is_ok_and(|saved| saved.contains("waiting"))
        })
        .await;
        if let Some(record) = newer_record {
            stub.write_history(SESSION, &format!("{asked}\n{record}\n"));
        } else {
            stub.wait_for_log("received.jsonl", 2).await;
        }
        tokio::time::timeout(Duration::from_secs(20), async {
            while gateway
                .outage_resumes
                .access(|chats| !chats.is_empty())
                .await
                .unwrap()
            {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("the cut-off chat never settled");
        let (turns, _) = gateway
            .claude_history
            .read_projection(THREAD, None, |projection, file, _| {
                projection.thread_turns(file, 1 << 20)
            })
            .await
            .unwrap();
        let failed = turns.iter().find(|turn| turn["id"] == turn_id).unwrap();
        let error = failed["error"]["message"].as_str().unwrap();
        assert!(error.contains("API Error: 530"), "{error}");
        assert!(error.contains("continue this chat by itself"), "{error}");
        let received = stub.log("received.jsonl");
        gateway.stop().await.unwrap();
        drop(agent);
        ingress.await.unwrap();
        received
    }
}
