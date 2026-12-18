use super::*;
use crate::identity::HostIdentity;
use crate::platform::process::{ProcessInstance, identify_instance};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub(crate) const PREFIX: &str = "wait:";
pub(crate) const LOG_LIMIT: u64 = 1024 * 1024;
const RESERVE: u64 = LOG_LIMIT + 3 * MAX_AGENT_BYTES;
const DAY: i64 = 86_400_000;

pub(crate) fn directory(root: &Path, id: &str) -> Result<PathBuf> {
    ensure!(
        id.strip_prefix(PREFIX)
            .is_some_and(crate::ids::is_session_uuid),
        "invalid wait ID"
    );
    Ok(root.join("waits").join(id))
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(crate) enum Outcome {
    Exited { code: i32, log_complete: bool },
    Signalled { signal: i32, log_complete: bool },
    LaunchFailed,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum Wake {
    Armed,
    Pending { text: String, since_ms: i64 },
    Accepted,
    Cancelled,
    Attention { reason: String },
    Failed { reason: String },
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct WaitRecord {
    #[serde(skip)]
    next_check_ms: i64,
    pub id: String,
    pub host: HostIdentity,
    pub owner: ConversationIdentity,
    pub chat: String,
    pub label: String,
    pub runner: ProcessInstance,
    pub expires_at_ms: i64,
    pub wake: Wake,
    pub result: Option<Outcome>,
}

impl WaitRecord {
    fn reservation(&self) -> u64 {
        if self.result.is_none() {
            RESERVE
        } else {
            MAX_AGENT_BYTES
        }
    }

    fn status(&self, root: &Path) -> Result<Value> {
        let log = directory(root, &self.id)?.join("output.log");
        Ok(
            json!({"id":self.id,"label":self.label,"log":log,"runnerPid":self.runner.pid,
            "expiresAtMs":self.expires_at_ms,"result":self.result,"wake":match &self.wake {
                Wake::Pending{..} => json!({"kind":"pending"}),
                wake => json!(wake)
            }}),
        )
    }

    fn observe(&mut self, root: &Path, now: i64) -> Result<()> {
        let mut lost = false;
        if self.result.is_none() && matches!(self.wake, Wake::Armed | Wake::Cancelled) {
            let alive = identify_instance(self.runner.pid).map(|p| p == Some(self.runner));
            let path = directory(root, &self.id)?.join("result.json");
            match private_state::read_bounded(&path, 1024) {
                Ok(Some(bytes)) => self.result = Some(serde_json::from_slice(&bytes)?),
                Ok(None) => lost = matches!(alive, Ok(false)),
                Err(error) => bail!("invalid wait result: {error:?}"),
            }
        }
        if !matches!(self.wake, Wake::Armed | Wake::Pending { .. }) {
            return Ok(());
        }
        if now >= self.expires_at_ms {
            self.wake = Wake::Attention {
                reason: "Wait expired. Wake delivery unconfirmed.".into(),
            };
        } else if self.wake == Wake::Armed {
            let (outcome, complete) = match &self.result {
                None if lost => ("runner disappeared. Command outcome unknown. Check the original work before retrying".into(),false),
                None => return Ok(()),
                Some(Outcome::Exited { code, log_complete }) => (format!("exited {code}"), *log_complete),
                Some(Outcome::Signalled {
                    signal,
                    log_complete,
                }) => (format!("ended by signal {signal}"), *log_complete),
                Some(Outcome::LaunchFailed) => ("could not start".into(), false),
            };
            let log = directory(root, &self.id)?.join("output.log");
            let body = format!(
                "{} {outcome}. Wait {}. {}log {}",
                self.label,
                self.id,
                if complete { "" } else { "Incomplete " },
                log.display()
            );
            let text = crate::agents::envelope::message(
                &self.id,
                &crate::agents::envelope::Sender {
                    agent_id: &self.chat,
                    provider: self.owner.provider.as_str(),
                    host: &self.host.host_id,
                    reply_tool: "message_agent",
                    reply_target: &format!("{}:{}", self.host.host_id, self.chat),
                },
                &body,
            )?;
            self.wake = Wake::Pending {
                text,
                since_ms: now,
            };
        }
        Ok(())
    }
}

impl Inner {
    pub(super) fn load_waits(&mut self) -> Result<()> {
        for entry in std::fs::read_dir(self.root.join("waits"))? {
            let dir = entry?.path();
            let Some(name) = dir.file_name().and_then(|s| s.to_str()) else {
                continue;
            };
            if directory(&self.root, name).is_err() {
                continue;
            }
            let path = dir.join("wait.json");
            match read::<WaitRecord>(&path, MAX_AGENT_BYTES) {
                Ok(wait) if wait.id == name => {
                    self.waits.insert(wait.id.clone(), wait);
                }
                _ => tracing::warn!(
                    id = name,
                    "invalid command wait preserved, recovery unavailable"
                ),
            }
        }
        Ok(())
    }

    pub(super) fn reclaim_waits(&mut self, mut accounted: u64, incoming: u64) -> Result<u64> {
        let mut settled: Vec<_> = self
            .waits
            .values()
            .filter(|w| {
                matches!(
                    w.wake,
                    Wake::Accepted | Wake::Cancelled | Wake::Failed { .. }
                )
            })
            .map(|w| (w.expires_at_ms, w.id.clone()))
            .collect();
        settled.sort();
        for (_, id) in settled {
            if self.waits.len() < 256 && accounted + incoming + MUTATION_RESERVE <= MAX_STORE_BYTES
            {
                break;
            }
            let wait = &self.waits[&id];
            if !matches!(identify_instance(wait.runner.pid),Ok(p) if p!=Some(wait.runner)) {
                continue;
            }
            let path = directory(&self.root, &id)?;
            let bytes = tree_bytes(&path)? + wait.reservation();
            std::fs::remove_dir_all(path)?;
            self.waits.remove(&id);
            accounted = accounted.saturating_sub(bytes);
        }
        Ok(accounted)
    }

    pub(super) fn wait_reservations(&self) -> u64 {
        self.waits.values().map(WaitRecord::reservation).sum()
    }

    fn save_wait(&mut self, wait: WaitRecord) -> Result<()> {
        let bytes = serde_json::to_vec(&wait)?;
        ensure!(
            bytes.len() as u64 <= MAX_AGENT_BYTES,
            "wait exceeds storage limit"
        );
        private_state::replace(&directory(&self.root, &wait.id)?.join("wait.json"), &bytes)?;
        self.waits.insert(wait.id.clone(), wait);
        Ok(())
    }
}

pub(crate) enum WaitAction {
    List,
    Cancel(String),
    Stop,
}
impl JobStore {
    pub(crate) async fn register_wait(
        &self,
        host: HostIdentity,
        owner: ConversationIdentity,
        chat: String,
        label: String,
        runner: ProcessInstance,
    ) -> Result<Value> {
        self.access(move |inner| {
            ensure!(
                label.len() <= 80
                    && !label.is_empty()
                    && label
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || b"-_.".contains(&c)),
                "invalid command name"
            );
            let now = crate::time::unix_millis();
            ensure!(
                inner
                    .waits
                    .values()
                    .filter(|w| matches!(w.wake, Wake::Armed | Wake::Pending { .. }))
                    .count()
                    < 64,
                "wait capacity reached"
            );
            let accounted = inner.reclaim(now, RESERVE)?;
            ensure!(
                inner.waits.len() < 256
                    && accounted + RESERVE + MUTATION_RESERVE <= MAX_STORE_BYTES,
                "insufficient wait storage"
            );
            let wait = WaitRecord {
                next_check_ms: 0,
                id: format!("{PREFIX}{}", crate::ids::new_session_uuid()),
                host,
                owner,
                chat,
                label,
                runner,
                expires_at_ms: now + DAY,
                wake: Wake::Armed,
                result: None,
            };
            let dir = directory(&inner.root, &wait.id)?;
            private_state::ensure_private_directory(&dir)?;
            File::open(inner.root.join("waits"))?.sync_all()?;
            let reply = wait.status(&inner.root)?;
            inner.save_wait(wait)?;
            Ok(reply)
        })
        .await
    }

    pub(crate) async fn waits(&self, chat: String, action: WaitAction) -> Result<Value> {
        self.access(move |inner| {
            let cancel = match &action {
                WaitAction::Cancel(id) => Some(id),
                _ => None,
            };
            let mut rows = Vec::new();
            for mut wait in inner
                .waits
                .values()
                .filter(|w| w.chat == chat && cancel.is_none_or(|id| *id == w.id))
                .cloned()
                .collect::<Vec<_>>()
            {
                if !matches!(action, WaitAction::List)
                    && matches!(wait.wake, Wake::Armed | Wake::Pending { .. })
                {
                    wait.wake = Wake::Cancelled;
                    inner.save_wait(wait.clone())?;
                }
                rows.push(wait.status(&inner.root)?);
            }
            ensure!(
                cancel.is_none() || !rows.is_empty(),
                "no such wait in this chat"
            );
            Ok(json!(rows))
        })
        .await
    }

    pub(crate) async fn scan_waits(&self, now: i64) -> Result<(Vec<WaitRecord>, bool)> {
        self.access(move |inner| {
            let mut ready = Vec::new();
            let mut active = false;
            for mut wait in inner.waits.values().cloned().collect::<Vec<_>>() {
                if now >= wait.expires_at_ms + DAY
                    && !matches!(
                        wait.wake,
                        Wake::Armed | Wake::Pending { .. } | Wake::Attention { .. }
                    )
                    && matches!(identify_instance(wait.runner.pid),Ok(p) if p!=Some(wait.runner))
                {
                    std::fs::remove_dir_all(directory(&inner.root, &wait.id)?)?;
                    inner.waits.remove(&wait.id);
                    continue;
                }
                if let Err(error) = wait.observe(&inner.root, now) {
                    tracing::warn!(id=%wait.id,%error,"wait result unavailable");
                    if wait.wake == Wake::Armed {
                        wait.wake = Wake::Attention {
                            reason: "Cannot read command result. Outcome unknown.".into(),
                        };
                    }
                }
                let old = &inner.waits[&wait.id];
                if wait.result != old.result || wait.wake != old.wake {
                    inner.save_wait(wait.clone())?;
                }
                active |= matches!(
                    wait.wake,
                    Wake::Armed | Wake::Pending { .. } | Wake::Attention { .. }
                ) || (wait.wake == Wake::Cancelled
                    && wait.result.is_none()
                    && now < wait.expires_at_ms);
                match wait.wake {
                    Wake::Pending { since_ms, .. } if now >= wait.next_check_ms => {
                        let age = std::time::Duration::from_millis(
                            now.saturating_sub(since_ms).max(0) as u64,
                        );
                        let delay = super::super::schedule::interval(age);
                        inner
                            .waits
                            .get_mut(&wait.id)
                            .context("missing pending wait")?
                            .next_check_ms = now + delay.as_millis() as i64;
                        ready.push(wait);
                    }
                    Wake::Attention { .. } => ready.push(wait),
                    _ => {}
                }
            }
            Ok((ready, active))
        })
        .await
    }

    pub(crate) async fn pending_wait(&self, id: String) -> Result<bool> {
        self.access(move |inner| {
            Ok(inner
                .waits
                .get(&id)
                .is_some_and(|wait| matches!(wait.wake, Wake::Pending { .. })))
        })
        .await
    }

    pub(crate) async fn update_wake(&self, id: String, wake: Wake) -> Result<()> {
        self.access(move |inner| {
            let mut wait = inner.waits.get(&id).context("unknown wait")?.clone();
            if wait.wake != Wake::Cancelled && wait.wake != wake {
                wait.wake = wake;
                inner.save_wait(wait)?;
            }
            Ok(())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::process::identify_instance;

    #[tokio::test]
    async fn result_beats_runner_death_and_survives_reopen_and_duplicate_report() {
        let root = tempfile::tempdir().unwrap();
        let host = HostIdentity {
            host_id: crate::ids::new_session_uuid(),
            incarnation: crate::ids::new_session_uuid(),
        };
        let chat = crate::ids::new_session_uuid();
        let owner = ConversationIdentity {
            thread_id: chat.clone(),
            provider_home: ProviderHome::Known {
                path: root.path().to_owned(),
            },
            provider: Provider::Codex,
        };
        let store = JobStore::open(root.path().to_owned()).await.unwrap();
        let runner = identify_instance(std::process::id() as i32)
            .unwrap()
            .unwrap();
        let mut dead = runner;
        dead.pid = i32::MAX;
        let mut ids = Vec::new();
        for process in [dead, dead, runner, runner] {
            let row = store
                .register_wait(
                    host.clone(),
                    owner.clone(),
                    chat.clone(),
                    "build".into(),
                    process,
                )
                .await
                .unwrap();
            ids.push(row["id"].as_str().unwrap().to_owned());
        }
        let path = directory(root.path(), &ids[0]).unwrap().join("result.json");
        let bytes = serde_json::to_vec(&Outcome::Exited {
            code: 7,
            log_complete: true,
        })
        .unwrap();
        assert_eq!(
            private_state::create_new(&path, &bytes).unwrap(),
            private_state::Creation::Created
        );
        assert_eq!(
            private_state::create_new(&path, b"{}").unwrap(),
            private_state::Creation::AlreadyExists
        );
        assert!(directory(root.path(), "wait:../other").is_err());
        assert!(
            store
                .waits("other".into(), WaitAction::Cancel(ids[2].clone()))
                .await
                .is_err()
        );
        store
            .waits(chat.clone(), WaitAction::Cancel(ids[2].clone()))
            .await
            .unwrap();
        drop(store);
        let store = JobStore::open(root.path().to_owned()).await.unwrap();
        let now = crate::time::unix_millis();
        let (ready, _) = store.scan_waits(now).await.unwrap();
        assert_eq!(ready.len(), 2);
        let find = |index: usize| ready.iter().find(|r| r.id == ids[index]).unwrap();
        assert!(matches!(&find(0).wake,Wake::Pending{text,..} if text.contains("exited 7")));
        assert!(matches!(&find(1).wake,Wake::Pending{text,..} if text.contains("outcome unknown")));
        let (ready, _) = store.scan_waits(now + DAY + 1).await.unwrap();
        assert!(ready.iter().any(|r| r.id == ids[3]
            && matches!(&r.wake,Wake::Attention{reason} if reason.contains("expired"))));
        let rows = store.waits(chat, WaitAction::List).await.unwrap();
        assert!(
            rows.as_array()
                .unwrap()
                .iter()
                .any(|r| r["id"] == ids[2] && r["wake"]["kind"] == "cancelled")
        );
    }
}
