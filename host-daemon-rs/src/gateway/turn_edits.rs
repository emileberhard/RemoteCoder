use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, Weak};

use indexmap::IndexMap;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use super::Gateway;
use super::rpc_methods::decode_params;
use super::transport::ClientFrame;
use crate::edits::{Edits, Surroundings, TurnEdits, Work};
use crate::notifications::history::NotificationOrigin;
use crate::rpc::RpcResult;
use crate::turns::TurnKey;

const MAXIMUM_HEADERS: usize = 1024;
const MAXIMUM_ANCESTORS: usize = 16;

struct Header {
    folder: Option<PathBuf>,
    parent: Option<String>,
}

pub(crate) struct Recorder {
    pub(super) edits: Edits,
    headers: Mutex<IndexMap<String, Header>>,
}

struct Conversations(Weak<Gateway>);

impl Surroundings for Conversations {
    async fn ancestors(&self, thread: &str) -> Vec<String> {
        match self.0.upgrade() {
            Some(gateway) => gateway.local_ancestors(thread).await,
            None => Vec::new(),
        }
    }

    async fn publish(&self, thread: &str, edits: TurnEdits) {
        if let Some(gateway) = self.0.upgrade() {
            gateway.publish_turn_edits(thread, &edits).await;
        }
    }
}

fn folder(value: &Value) -> Option<PathBuf> {
    value
        .as_str()
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
}

fn work(item: &Value) -> Option<Work> {
    match item["type"].as_str()? {
        "commandExecution" => Some(Work {
            folder: folder(&item["cwd"]),
            command: item["command"].as_str()?.to_owned(),
            files: Vec::new(),
        }),
        "fileChange" => Some(Work {
            folder: None,
            command: String::new(),
            files: item["changes"]
                .as_array()?
                .iter()
                .flat_map(|change| {
                    [
                        &change["path"],
                        &change["kind"]["movePath"],
                        &change["kind"]["move_path"],
                    ]
                })
                .filter_map(Value::as_str)
                .map(PathBuf::from)
                .collect(),
        }),
        "dynamicToolCall" if matches!(item["tool"].as_str(), Some("Agent" | "Task")) => {
            Some(Work::default())
        }
        _ => None,
    }
}

impl Recorder {
    pub(super) fn new(state: Option<&std::path::Path>) -> Self {
        Self {
            edits: Edits::new(state),
            headers: Mutex::default(),
        }
    }

    pub(super) fn observe_header(&self, header: &Value) {
        let Some(thread) = header["id"].as_str() else {
            return;
        };
        let mut headers = self.headers.lock().expect("thread headers poisoned");
        headers.shift_remove(thread);
        headers.insert(
            thread.to_owned(),
            Header {
                folder: folder(&header["cwd"]),
                parent: header["parentThreadId"].as_str().map(str::to_owned),
            },
        );
        if headers.len() > MAXIMUM_HEADERS {
            headers.shift_remove_index(0);
        }
    }

    fn header<T>(&self, thread: &str, read: impl FnOnce(&Header) -> Option<T>) -> Option<T> {
        self.headers
            .lock()
            .expect("thread headers poisoned")
            .get(thread)
            .and_then(read)
    }
}

impl Gateway {
    pub(super) fn start_turn_edits(self: &Arc<Self>) {
        let gateway = Arc::clone(self);
        self.edit_tasks
            .spawn_graceful("turn edits", |shutdown: CancellationToken| async move {
                gateway
                    .turn_edits
                    .edits
                    .run(Conversations(Arc::downgrade(&gateway)), shutdown)
                    .await
            });
    }

    pub(super) fn note_edit_event(&self, message: &Value) {
        let params = &message["params"];
        let Some(native) = params["threadId"].as_str() else {
            return;
        };
        let method = message["method"].as_str().unwrap_or_default();
        let turn = match method {
            "turn/started" | "turn/completed" => &params["turn"]["id"],
            "item/started" | "item/completed" => &params["turnId"],
            _ => return,
        };
        let Some(turn) = turn.as_str() else {
            return;
        };
        let turn = TurnKey::new(self.public_thread(native), turn);
        let folder = || {
            folder(&params["cwd"]).or_else(|| {
                self.turn_edits
                    .header(native, |header| header.folder.clone())
            })
        };
        let edits = &self.turn_edits.edits;
        let item = &params["item"];
        match (method, item["id"].as_str()) {
            ("turn/started", _) => edits.turn_started(turn, folder()),
            ("turn/completed", _) => edits.turn_ended(turn),
            ("item/started", Some(id)) => {
                if let Some(work) = work(item) {
                    let at = params["startedAtMs"].as_i64();
                    edits.work_started(turn, folder(), id.to_owned(), work, at);
                }
            }
            ("item/completed", Some(id)) => {
                if work(item).is_some() {
                    let background = item["rcBackgroundTaskId"].as_str().map(str::to_owned);
                    edits.work_ended(turn, id.to_owned(), background);
                }
            }
            _ => {}
        }
    }

    pub(super) fn note_background_tasks(
        &self,
        thread: &str,
        running: HashSet<String>,
        stopped: bool,
    ) {
        self.turn_edits
            .edits
            .background(self.public_thread(thread), running, stopped);
    }

    async fn local_ancestors(&self, thread: &str) -> Vec<String> {
        let mut found: Vec<String> = Vec::new();
        let mut current = thread.to_owned();
        while found.len() < MAXIMUM_ANCESTORS
            && let Some(parent) = self.local_parent(&current).await
        {
            let parent = self.public_thread(&parent);
            if parent == thread || found.contains(&parent) {
                break;
            }
            found.push(parent.clone());
            current = parent;
        }
        found
    }

    async fn local_parent(&self, thread: &str) -> Option<String> {
        if let Some(parent) = self
            .turn_edits
            .header(thread, |header| header.parent.clone())
        {
            return Some(parent);
        }
        let conversation = self.agent_conversation(thread).ok()?;
        let parent = self
            .jobs
            .agent_for_conversation(&conversation)
            .await
            .ok()??
            .parent?;
        let host = self.host_identity().await.ok()?;
        (parent.host_id == host.host_id).then_some(parent.thread_id)
    }

    async fn publish_turn_edits(&self, thread: &str, edits: &TurnEdits) {
        let message = json!({
            "method": "edits/updated",
            "params": {"threadId": thread, "edits": edits},
        });
        let frame = match ClientFrame::encode(&message) {
            Ok(frame) => frame,
            Err(error) => {
                tracing::warn!(%error, "failed to encode a turn's edits");
                return;
            }
        };
        let sequence = match frame.text() {
            Some(raw) => Some(
                self.record_notification_history(
                    raw,
                    Some(thread.to_owned()),
                    NotificationOrigin::Provider,
                )
                .await
                .sequence,
            ),
            None => None,
        };
        match frame.stamp(&message, sequence) {
            Ok(frame) => self.broadcast_claude_content(&frame, &message),
            Err(error) => tracing::warn!(%error, "failed to annotate a turn's edits"),
        }
    }

    pub(super) async fn edits_rpc(&self, params: Value) -> RpcResult {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct Read {
            thread_id: String,
            #[serde(default)]
            turn_id: Option<String>,
        }
        let Read { thread_id, turn_id } = decode_params(params)?;
        let review = self
            .turn_edits
            .edits
            .review(self.public_thread(&thread_id), turn_id)
            .await?;
        Ok(json!(review))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gateway::ClientCommand;
    use crate::gateway::tests::test_client;
    use crate::test_support::TestGateway;
    use tokio::sync::mpsc;

    fn git(folder: &std::path::Path, arguments: &[&str]) {
        let status = std::process::Command::new("git")
            .args(arguments)
            .current_dir(folder)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .status()
            .unwrap();
        assert!(status.success());
    }

    #[tokio::test]
    async fn a_background_command_reaches_only_the_clients_that_follow_its_chat() {
        let folder = tempfile::tempdir().unwrap();
        let checkout = std::fs::canonicalize(folder.path()).unwrap();
        git(&checkout, &["init", "-q"]);
        let gateway = TestGateway::new();
        gateway.start_turn_edits();
        let clients = ["chat", "other"].map(|thread| {
            let (sender, receiver) = mpsc::channel(32);
            let id = thread.len() as u64;
            let client = test_client(id, sender);
            client
                .content_subscriptions
                .replace_threads(HashSet::from([thread.to_owned()]));
            gateway.clients.insert(id, client);
            receiver
        });
        let [mut following, mut elsewhere] = clients;
        let item = |method: &str, extra: Value| {
            let mut item = json!({
                "id": "command", "type": "commandExecution", "cwd": checkout, "command": "make &",
            });
            item.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            json!({"method": method, "params": {"threadId": "chat", "turnId": "turn", "item": item}})
        };
        gateway.note_edit_event(&json!({
            "method": "turn/started",
            "params": {"threadId": "chat", "turn": {"id": "turn"}, "cwd": checkout},
        }));
        gateway.note_edit_event(&item("item/started", json!({})));
        gateway.note_edit_event(&item("item/completed", json!({"rcBackgroundTaskId": "task"})));
        gateway.note_background_tasks("chat", HashSet::from(["task".to_owned()]), false);
        std::fs::write(checkout.join("built.txt"), "one\ntwo\n").unwrap();
        gateway.note_background_tasks("chat", HashSet::new(), false);

        let edits = loop {
            let Some(ClientCommand::Text(text)) = following.recv().await else {
                panic!("expected the turn's edits")
            };
            let message: Value = serde_json::from_str(&text).unwrap();
            assert_eq!(message["method"], "edits/updated");
            assert_eq!(message["params"]["threadId"], "chat");
            let edits = &message["params"]["edits"];
            if edits["files"] != json!([]) {
                break edits.clone();
            }
        };
        assert_eq!(edits["files"][0]["path"], "built.txt");
        assert_eq!(edits["files"][0]["lines"], json!({"additions": 2, "deletions": 0}));
        assert!(elsewhere.try_recv().is_err());

        let read = |turn: Value| gateway.edits_rpc(json!({"threadId": "chat", "turnId": turn}));
        let review = read(json!("turn")).await.unwrap();
        assert_eq!(review["files"][0]["patch"], "@@ -0,0 +1,2 @@\n+one\n+two\n");
        assert_eq!(review["files"], read(Value::Null).await.unwrap()["files"]);
        assert_eq!(read(json!("unknown")).await.unwrap()["files"], json!([]));
    }
}
