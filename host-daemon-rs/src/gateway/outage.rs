use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{Mutex, Notify};

use super::Gateway;
use crate::agents::jobs::model::DeliveryState;
use crate::agents::jobs::retry::{MAX_PROVIDER_RETRIES, retry_at_ms};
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
        let before = chats.clone();
        let result = update(chats);
        if before != *chats {
            if let Some(path) = &self.path {
                private_state::write_json(path, chats)?;
            }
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
            schedule(chats, turn, attempts, now_ms, jitter);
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

    async fn dispatch(&self, turn: &TurnKey) -> Result<bool> {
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
                })
                .is_some()
        })
        .await
    }

    async fn refused(&self, turn: &TurnKey, now_ms: i64, jitter: u64) -> Result<()> {
        self.access(|chats| {
            if let Some(cut_off) = chats.get(turn.thread_id())
                && cut_off.failed_turn_id == turn.turn_id()
                && cut_off.phase == Phase::Dispatched
            {
                let attempts = cut_off.attempts;
                chats.remove(turn.thread_id());
                schedule(chats, turn, attempts, now_ms, jitter);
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

fn schedule(chats: &mut Chats, turn: &TurnKey, attempts: usize, now_ms: i64, jitter: u64) {
    if attempts < MAX_PROVIDER_RETRIES {
        chats.insert(
            turn.thread_id().to_owned(),
            CutOff {
                failed_turn_id: turn.turn_id().to_owned(),
                attempts,
                phase: Phase::Waiting {
                    resume_at_ms: retry_at_ms(now_ms, attempts, jitter),
                },
            },
        );
    }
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

    pub(super) async fn note_started_turn(&self, notification: &Value) {
        if notification["method"] == "turn/started"
            && let Some(thread) = notification["params"]["threadId"].as_str()
            && let Some(turn) = notification["params"]["turn"]["id"].as_str()
            && let Err(error) = self.outage_resumes.started(thread, turn).await
        {
            tracing::warn!(thread_id = thread, error = %format!("{error:#}"), "outage resumes could not be updated");
        }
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
        if self.is_draining() || !self.outage_resumes.dispatch(&turn).await? {
            return Ok(true);
        }
        let outcome = self.resume_chat(&turn).await;
        self.journal.runtime(
            "outage_resume",
            json!({"threadId":turn.thread_id(),"turnId":turn.turn_id(),
                "error":outcome.as_ref().err().map(|error| format!("{error:#}"))}),
        );
        match outcome {
            Ok(DeliveryState::Submitted { .. } | DeliveryState::Recorded { .. }) => {}
            Ok(DeliveryState::Uncertain { .. }) => self.outage_resumes.forget(&turn).await?,
            Ok(_) | Err(_) => {
                self.outage_resumes
                    .refused(&turn, crate::time::unix_millis(), jitter())
                    .await?;
            }
        }
        Ok(true)
    }

    async fn resume_chat(self: &Arc<Self>, turn: &TurnKey) -> Result<DeliveryState> {
        let thread = turn.thread_id();
        if self.switched_chat(thread).is_some() {
            bail!("the chat moved to another provider");
        }
        let response = self
            .deliver_job_input(
                &self.agent_conversation(thread)?,
                &format!("outage:{}", turn.turn_id()),
                NOTICE,
                None,
            )
            .await
            .map_err(|error| anyhow::anyhow!(error.message))?;
        Ok(serde_json::from_value(response["deliveryState"].clone())?)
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
            assert!(resumes.dispatch(&failed).await.unwrap());
            assert!(!resumes.dispatch(&failed).await.unwrap());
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
    }

    #[tokio::test]
    async fn a_chat_cut_off_by_an_outage_continues_once_by_itself() {
        let stub = StubClaude::new();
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
        agent
            .start_turn(ClaudeTurnRequest {
                claude_account: None,
                thread_id: THREAD.into(),
                session_uuid: SESSION.into(),
                first_turn: false,
                input: ClaudeUserInput::text("Deploy the site".into()),
                selection: ClaudeSelection {
                    model: "opus".into(),
                    effort: None,
                    fast: false,
                },
                cwd: stub.cwd.clone(),
            })
            .await
            .unwrap();
        let received = tokio::time::timeout(
            Duration::from_secs(20),
            stub.wait_for_log("received.jsonl", 2),
        )
        .await
        .expect("the cut-off chat never continued");
        assert!(
            received[1]
                .to_string()
                .contains("Automated notice from RemoteCoder")
        );
        assert!(!received[1].to_string().contains("Deploy the site"));
        tokio::time::sleep(2 * TICK).await;
        assert_eq!(stub.log("received.jsonl").len(), 2);
        assert_eq!(gateway.outage_resumes.next_due().await.unwrap(), None);
        gateway.stop().await.unwrap();
        drop(agent);
        ingress.await.unwrap();
    }
}
