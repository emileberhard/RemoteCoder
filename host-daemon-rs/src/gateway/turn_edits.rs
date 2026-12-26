use std::collections::{BTreeMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use anyhow::Result;
use indexmap::IndexMap;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use super::Gateway;
use super::rpc_methods::decode_params;
use super::transport::ClientFrame;
use crate::edits::{Ancestor, Edits, SharedPage, Source, Surroundings, TurnEdits, Work};
use crate::notifications::history::NotificationOrigin;
use crate::providers::claude::AgentWork;
use crate::rpc::{HISTORY_PAGE_RESPONSE_BUDGET, RpcResult};
use crate::turns::TurnKey;
use crate::wire::cluster::{AgentAddress, EditsParams, PROTOCOL};

const REVIEW_WAIT: Duration = Duration::from_secs(2);
const TURN_END_WAIT: Duration = Duration::from_secs(10);
const SETTLE_WAIT: Duration = Duration::from_secs(8);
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
    async fn ancestors(&self, thread: &str) -> Vec<Ancestor> {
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

    fn turn_ended(&self, turn: TurnKey, began_ms: i64) {
        if let Some(gateway) = self.0.upgrade() {
            let edits = Arc::clone(&gateway);
            gateway
                .edit_tasks
                .spawn("edits on other hosts", async move {
                    let missed = edits.gather_edits(&turn, began_ms, TURN_END_WAIT).await;
                    edits.turn_edits.edits.gathered(turn, missed).await
                });
        }
    }
}

fn folder(value: &Value) -> Option<PathBuf> {
    value
        .as_str()
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
}

fn started_at_ms(params: &Value) -> Option<i64> {
    let item = &params["item"];
    params["startedAtMs"]
        .as_i64()
        .or_else(|| item["startedAtMs"].as_i64())
        .or_else(|| {
            let completed_at_ms = params["completedAtMs"].as_i64()?;
            Some(completed_at_ms - item["durationMs"].as_i64()?)
        })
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
    pub(crate) fn start_turn_edits(self: &Arc<Self>) {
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

    pub(crate) fn note_edit_event(&self, message: &Value) {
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
        match (method, item["id"].as_str().zip(work(item))) {
            ("turn/started", _) => edits.turn_started(turn, folder()),
            ("turn/completed", _) => edits.turn_ended(turn),
            ("item/started", Some((id, work))) => {
                let started_at_ms = params["startedAtMs"].as_i64();
                edits.work_started(turn, folder(), id.to_owned(), work, started_at_ms);
            }
            ("item/completed", Some((id, work))) => {
                let background = item["rcBackgroundTaskId"].as_str().map(str::to_owned);
                let started_at_ms = started_at_ms(params);
                edits.work_ended(
                    turn,
                    folder(),
                    id.to_owned(),
                    work,
                    background,
                    started_at_ms,
                );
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

    pub(super) fn note_agent_work(&self, thread: &str, done: AgentWork) {
        self.turn_edits.edits.agent_worked(
            self.public_thread(thread),
            done.item,
            done.work,
            done.background,
            done.started_at_ms,
        );
    }

    async fn local_ancestors(&self, thread: &str) -> Vec<Ancestor> {
        let mut found: Vec<Ancestor> = Vec::new();
        let mut current = thread.to_owned();
        while found.len() < MAXIMUM_ANCESTORS
            && let Some(parent) = self.local_parent(&current).await
        {
            let running = {
                let core = self.core.lock().await;
                let active = core.turns.active_on_thread(&parent);
                active.map(|active| active.turn_id.clone())
            };
            let parent = self.public_thread(&parent);
            if parent == thread || found.iter().any(|known| known.thread == parent) {
                break;
            }
            found.push(Ancestor {
                thread: parent.clone(),
                running,
            });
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

    pub(super) async fn project_edits(&self, thread: &str, page: &mut Value) -> bool {
        let edits = &self.turn_edits.edits;
        edits
            .project(
                &self.public_thread(thread),
                page,
                HISTORY_PAGE_RESPONSE_BUDGET - 4096,
            )
            .await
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
        let thread = self.public_thread(&thread_id);
        let edits = &self.turn_edits.edits;
        let (turn, began_ms) = edits.current(thread.clone()).await?;
        let gathered = turn_id.as_deref().is_some_and(|id| id != turn.turn_id())
            || self
                .gather_edits(&turn, began_ms, REVIEW_WAIT)
                .await
                .is_none();
        let mut review = edits.review(thread, turn_id).await?;
        review.complete &= gathered;
        Ok(json!(review))
    }

    pub(super) async fn share_edits(&self, host: &str, request: EditsParams) -> Result<Value> {
        let store = self.jobs.store().await?;
        let mut threads = Vec::new();
        let mut working = false;
        for thread_id in request.parents {
            let parent = AgentAddress {
                host_id: host.to_owned(),
                thread_id,
            };
            let (conversations, active) = store.conversations_with_parent(parent).await?;
            working |= active;
            threads.extend(
                conversations
                    .iter()
                    .map(|conversation| self.public_thread(&conversation.thread_id)),
            );
        }
        let edits = &self.turn_edits.edits;
        let settled = tokio::time::timeout(SETTLE_WAIT, edits.settled(threads.clone())).await;
        let mut page = edits
            .shared(threads, request.after, request.since_ms, working)
            .await?;
        page.complete &= matches!(settled, Ok(Ok(())));
        Ok(json!(page))
    }

    async fn gather_edits(
        &self,
        turn: &TurnKey,
        began_ms: i64,
        wait: Duration,
    ) -> Option<Vec<String>> {
        let found = async {
            let parents = self.native_threads(turn.thread_id()).await?;
            let hosts = self.hosts_with_children(&parents).await?;
            Ok::<_, anyhow::Error>((parents, hosts))
        };
        let (parents, hosts) = match found.await {
            Ok(found) => found,
            Err(error) => {
                tracing::warn!(error = %format!("{error:#}"), "could not find agents on other hosts");
                return Some(Vec::new());
            }
        };
        let parents = &parents;
        let reads = hosts.into_iter().map(|(host, launched_at_ms)| async move {
            let read = self.read_host_edits(turn, parents, &host);
            let error = match tokio::time::timeout(wait, read).await {
                Ok(Ok(())) => return None,
                Ok(Err(error)) => format!("{error:#}"),
                Err(_) => "no answer".to_owned(),
            };
            let edits = &self.turn_edits.edits;
            let known = edits
                .position(turn.thread_id().to_owned(), host.clone())
                .await;
            let is_settled = launched_at_ms < began_ms
                && known.is_ok_and(|known| {
                    known.is_some_and(|position| {
                        !position.working && launched_at_ms < position.read_at_ms
                    })
                });
            if is_settled {
                return None;
            }
            tracing::warn!(%host, %error, "a turn goes without its agents' edits on another host");
            Some(host)
        });
        let missed: Vec<_> = futures_util::future::join_all(reads)
            .await
            .into_iter()
            .flatten()
            .collect();
        (!missed.is_empty()).then_some(missed)
    }

    async fn native_threads(&self, thread: &str) -> Result<Vec<String>> {
        let members = self.chat_members(thread).await?;
        Ok(members.into_iter().map(|member| member.native).collect())
    }

    async fn hosts_with_children(&self, parents: &[String]) -> Result<BTreeMap<String, i64>> {
        let host_id = &self.host_identity().await?.host_id;
        let store = self.jobs.store().await?;
        let mut hosts = BTreeMap::new();
        for thread_id in parents {
            let parent = AgentAddress {
                host_id: host_id.clone(),
                thread_id: thread_id.clone(),
            };
            for intent in store.parent_intents(parent).await? {
                let launched_at_ms =
                    crate::time::parse_rfc3339_millis(&intent.created_at).unwrap_or(i64::MAX);
                let latest = hosts.entry(intent.host).or_insert(launched_at_ms);
                *latest = launched_at_ms.max(*latest);
            }
        }
        Ok(hosts)
    }

    async fn read_host_edits(&self, turn: &TurnKey, parents: &[String], host: &str) -> Result<()> {
        let edits = &self.turn_edits.edits;
        let link = self.cluster_link().await?;
        let name = link.store.resolve(host).await?.name;
        loop {
            let position = edits
                .position(turn.thread_id().to_owned(), host.to_owned())
                .await?
                .unwrap_or_default();
            let request = EditsParams {
                protocol: PROTOCOL,
                parents: parents.to_vec(),
                after: position.after,
                since_ms: position.read_at_ms,
            };
            let page: SharedPage =
                serde_json::from_value(link.call(host, "agent/edits/read", json!(request)).await?)?;
            let more = page.more;
            let source = Source {
                host: host.to_owned(),
                name: name.clone(),
            };
            edits.receive(turn.clone(), source, page).await?;
            if !more {
                return Ok(());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gateway::ClientCommand;
    use crate::gateway::tests::test_client;
    use crate::providers::claude::translate::TurnTranslator;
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
            item.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            json!({"method": method, "params": {"threadId": "chat", "turnId": "turn", "item": item}})
        };
        gateway.note_edit_event(&json!({
            "method": "turn/started",
            "params": {"threadId": "chat", "turn": {"id": "turn"}, "cwd": checkout},
        }));
        gateway.note_edit_event(&item("item/started", json!({})));
        gateway.note_edit_event(&item(
            "item/completed",
            json!({"rcBackgroundTaskId": "task"}),
        ));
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
        assert_eq!(
            edits["files"][0]["lines"],
            json!({"additions": 2, "deletions": 0})
        );
        assert!(elsewhere.try_recv().is_err());

        let read = |turn: Value| gateway.edits_rpc(json!({"threadId": "chat", "turnId": turn}));
        let review = read(json!("turn")).await.unwrap();
        assert_eq!(review["files"][0]["patch"], "@@ -0,0 +1,2 @@\n+one\n+two\n");
        assert_eq!(review["files"], read(Value::Null).await.unwrap()["files"]);
        assert_eq!(read(json!("unknown")).await.unwrap()["files"], json!([]));
    }

    struct Shell<'a> {
        gateway: &'a TestGateway,
        translator: TurnTranslator,
        folder: PathBuf,
    }

    impl<'a> Shell<'a> {
        fn new(gateway: &'a TestGateway, session: &std::path::Path) -> Self {
            let session = session.to_str().unwrap().to_owned();
            let mut translator = TurnTranslator::new(
                "claude_chat".into(),
                "turn".into(),
                session.clone(),
                None,
                crate::time::unix_millis(),
                Arc::default(),
            );
            translator.set_folder(Some(session.clone()));
            gateway.note_edit_event(&translator.turn_started());
            Self {
                gateway,
                translator,
                folder: session.into(),
            }
        }

        fn take(&mut self, frame: &Value) {
            for notification in self.translator.handle(frame).notifications {
                self.gateway.note_edit_event(&notification);
            }
        }

        fn run(&mut self, id: &str, command: &str) {
            self.take(&json!({"type":"assistant", "message":{"content":[
                {"type":"tool_use", "id":id, "name":"Bash", "input":{"command":command}}]}}));
            let output = std::process::Command::new("/bin/sh")
                .args(["-ec", &format!("{command}\npwd -P")])
                .current_dir(&self.folder)
                .envs([
                    ("GIT_CONFIG_GLOBAL", "/dev/null"),
                    ("GIT_AUTHOR_NAME", "Tests"),
                    ("GIT_AUTHOR_EMAIL", "tests@example.invalid"),
                    ("GIT_COMMITTER_NAME", "Tests"),
                    ("GIT_COMMITTER_EMAIL", "tests@example.invalid"),
                ])
                .output()
                .unwrap();
            assert!(output.status.success(), "{command}: {output:?}");
            let printed = String::from_utf8(output.stdout).unwrap();
            self.folder = printed.lines().last().unwrap().into();
            self.take(
                &json!({"type":"control_request", "request":{"subtype":"hook_callback",
                "input":{"tool_use_id":id, "cwd":self.folder}}}),
            );
            self.take(&json!({"type":"user", "message":{"content":[
                {"type":"tool_result", "tool_use_id":id, "content":""}]}}));
        }
    }

    #[tokio::test]
    async fn a_claude_turn_counts_what_it_edited_after_changing_folder() {
        let directory = tempfile::tempdir().unwrap();
        let top = std::fs::canonicalize(directory.path()).unwrap();
        for name in ["session", "other"] {
            let folder = top.join(name);
            std::fs::create_dir(&folder).unwrap();
            git(&folder, &["init", "-q", "-b", "main"]);
        }
        let gateway = TestGateway::new();
        gateway.start_turn_edits();
        let mut shell = Shell::new(&gateway, &top.join("session"));
        shell.run("enter", "cd ../other; git commit -q --allow-empty -m first");
        shell.run("edit", "echo one > a.txt");
        shell.run("tree", "git worktree add -q -b side ../tree; cd ../tree");
        shell.run(
            "commit",
            "echo two > b.txt; git add b.txt; git commit -qm side",
        );
        shell.run(
            "land",
            "cd ../other; git merge -q --ff-only side; git worktree remove ../tree",
        );
        let mut resumed = Shell::new(&gateway, &top.join("session"));
        resumed.run("again", "cd ../other");
        resumed.run("last", "echo three > c.txt");
        let ended = resumed.translator.turn_completed("completed", None, None);
        gateway.note_edit_event(&ended);

        let turn = json!({"threadId": "claude_chat", "turnId": "turn"});
        let review = loop {
            let settled = gateway.turn_edits.edits.settled(vec!["claude_chat".into()]);
            settled.await.unwrap();
            let review = gateway.edits_rpc(turn.clone()).await.unwrap();
            if review["files"].as_array().unwrap().len() == 3 {
                break review;
            }
        };
        assert_eq!(review["complete"], true);
        let paths = ["a.txt", "b.txt", "c.txt"];
        for (file, path) in review["files"].as_array().unwrap().iter().zip(paths) {
            assert_eq!(file["path"], path);
            assert_eq!(file["lines"], json!({"additions": 1, "deletions": 0}));
        }
    }
}
