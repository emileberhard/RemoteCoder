use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};
use tokio::sync::mpsc;

use super::{Antigravity, AntigravityEvent, AntigravitySettings, SessionContext, TurnRequest};
use crate::rpc::error::RpcCode;
use crate::wire::gateway::ConversationSettingsUpdate;

const FIXTURE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../protocol-fixtures/antigravity/acp-frames.json"
);

const FAKE_AGENT: &str = r#"
import json, os, sqlite3, sys, threading, queue, time
if sys.argv[1:2] == ["probe"] or MODE == "exit_at_start":
    sys.exit(0)
if sys.argv[1:2] == ["--version"]:
    print("1.5.25")
    sys.exit(0)
if sys.argv[1:2] == ["models"]:
    listed = json.load(open(os.path.join(os.environ["HOME"], ".gemini", "config", "config.json")))["models"]["list"]
    for entry in listed:
        print(entry["modelId"] + "\t" + (entry["modelId"] if "custom" in entry["modelId"] else "Known " + entry["modelId"]))
    sys.exit(0)
if sys.argv[1:3] == ["-p", "/usage"]:
    with open(LOG + ".usage", "a") as usage_log:
        usage_log.write(" ".join(sys.argv[1:]) + "\n")
    bucket = lambda id, window, left, reset: {"id": id, "window": window, "remaining_fraction": left, "reset_time": reset}
    print(json.dumps({"status": "SUCCESS", "num_turns": 0, "usage": {"total_tokens": 0},
        "command": {"name": "usage", "data": {"groups": [
            {"name": "Gemini Models", "buckets": [bucket("gemini-weekly", "weekly", 0 if MODE == "routed_exhausted" else 0.75, "2099-12-06T21:55:19Z"),
                bucket("gemini-5h", "5h", 1, "1970-01-01T00:00:00Z")]},
            {"name": "Claude and GPT models", "buckets": [bucket("3p-weekly", "weekly", 1, "1970-01-01T00:00:00Z")]}]}}}))
    sys.exit(0)
frames = json.load(open(FIXTURE))["frames"]
log = open(LOG, "a")
incoming = queue.Queue()
answers = queue.Queue()
cancelled = threading.Event()
SESSION = "fake-session"
fork_number = 0
forks = []

def conversations():
    profile = sys.argv[sys.argv.index("--gemini-dir") + 1]
    store = sys.argv[sys.argv.index("--app-data-dir") + 1]
    return os.path.join(profile, store, "conversations")

def router_models():
    path = os.path.join(sys.argv[sys.argv.index("--gemini-dir") + 1], "config", "config.json")
    models = {}
    for entry in json.load(open(path))["models"]["list"]:
        base, _, level = entry["modelId"].rpartition("-")
        if level in ("low", "medium", "high", "xhigh"):
            models.setdefault(base, []).append(level)
        else:
            models.setdefault(entry["modelId"], [])
    return models

def reader():
    for line in sys.stdin:
        message = json.loads(line)
        log.write(json.dumps({**message, "_processCwd": os.getcwd(), "_argv": sys.argv[1:], "_pid": os.getpid(), "_coordinationSocket": os.environ.get("RC_AGENT_JOB_SOCKET")}) + "\n"); log.flush()
        if message.get("method") == "session/cancel":
            cancelled.set()
        (incoming if "method" in message else answers).put(message)
    incoming.put(None)
    answers.put(None)

def send(message):
    sys.stdout.write(json.dumps(message) + "\n"); sys.stdout.flush()

def result(request, value):
    send({"jsonrpc": "2.0", "id": request["id"], "result": value})

def update(frame, **changes):
    message = json.loads(json.dumps(frames[frame]))
    message["params"]["sessionId"] = SESSION
    message["params"]["update"].update(changes)
    send(message)

def config(model):
    options = json.loads(json.dumps(frames["sessionNewResponse"]["result"]["configOptions"]))
    for option in options:
        if option["id"] == "model":
            option["currentValue"] = model
    if os.getenv("AGY_LLM_GATEWAY_URL"):
        models = router_models()
        for option in options:
            if option["id"] == "model":
                option["options"] = [{"value": model, "name": model} for model in models]
            if option["id"] == "thought_level":
                option["options"] = [{"value": level, "name": level} for level in models.get(model, [])]
        return [option for option in options if option["id"] != "thought_level" or option["options"]]
    return options

state = {"model": "gemini-3.8-flash" if MODE == "neon_unselected" else "gemini-4-neon",
    "effort": None if MODE == "routed_exhausted" else "high"}

def current():
    options = config(state["model"])
    for option in options:
        if option["id"] == "thought_level":
            option["currentValue"] = state["effort"]
    return options

def prompt(request):
    text = request["params"]["prompt"][0]["text"]
    if os.getenv("AGY_LLM_GATEWAY_URL"):
        assert os.getenv("AGY_LLM_GATEWAY_API_KEY") == "fixture-only-router-key"
        assert os.getenv("AGY_LLM_GATEWAY_WIRE_PROTOCOL") == "genai"
        assert "AGY_LLM_GATEWAY_MODELS" not in os.environ
        headers = json.loads(os.environ["AGY_LLM_GATEWAY_HEADERS"])
        assert headers["X-Llm-Router-Thread"].startswith("antigravity_")
        payload = {"headers": headers, "model": state["model"], "effort": state["effort"]}
        import urllib.request
        fixture_request = urllib.request.Request(os.environ["AGY_LLM_GATEWAY_URL"] + "/fixture/prompt",
            data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(fixture_request) as response:
            assert response.status == 200
    if text == "steer hold":
        update("agentMessageChunk", content={"type": "text", "text": "first part"})
        if cancelled.wait(10):
            result(request, frames["promptResponseCancelled"]["result"]); return
        return
    if text == "steered prompt":
        update("agentMessageChunk", content={"type": "text", "text": "steered reply"})
        result(request, frames["promptResponseEndTurn"]["result"]); return
    if text == "slow":
        for index in range(100):
            if cancelled.is_set():
                result(request, frames["promptResponseCancelled"]["result"]); return
            update("agentMessageChunk", content={"type": "text", "text": "word%d " % index})
            time.sleep(0.05)
        result(request, frames["promptResponseEndTurn"]["result"]); return
    if text == "quiet until cancelled":
        cancelled.wait(10)
        result(request, frames["promptResponseCancelled"]["result"]); return
    if text in ("flood", "held flood"):
        for index in range(1100):
            if cancelled.is_set():
                result(request, frames["promptResponseCancelled"]["result"]); return
            update("agentMessageChunk", content={"type": "text", "text": "x" * 1024})
        if cancelled.wait(5):
            if text == "held flood":
                release = os.path.join(os.path.dirname(LOG), "release")
                while not os.path.exists(release):
                    time.sleep(0.01)
            result(request, frames["promptResponseCancelled"]["result"]); return
        result(request, frames["promptResponseEndTurn"]["result"]); return
    if text == "tool":
        update("toolCall")
        update("toolCallUpdateFailed", status="completed", rawOutput={"output": "fixture command output", "exit_code": 0})
        update("agentMessageChunk", content={"type": "text", "text": "Done."})
        result(request, frames["promptResponseEndTurn"]["result"]); return
    if text == "think":
        update("agentThoughtChunk")
        update("agentMessageChunk", content={"type": "text", "text": "Looking it up. "})
        update("searchToolCall")
        update("searchToolCallCompleted")
        update("agentThoughtChunk", content={"type": "text", "text": "**Checking**\n\nThe date is confirmed."})
        update("agentMessageChunk", content={"type": "text", "text": "Done."})
        update("usageUpdate", used=9296)
        result(request, frames["promptResponseEndTurn"]["result"]); return
    if text == "held":
        update("agentMessageChunk", content={"type": "text", "text": "Done."})
        release = os.path.join(os.path.dirname(LOG), "release")
        for _ in range(2000):
            if cancelled.is_set():
                result(request, frames["promptResponseCancelled"]["result"]); return
            if os.path.exists(release):
                result(request, frames["promptResponseEndTurn"]["result"]); return
            time.sleep(0.01)
        result(request, frames["promptResponseCancelled"]["result"]); return
    if text == "slow_tool":
        update("agentThoughtChunk")
        update("toolCall")
        cancelled.wait(10)
        result(request, frames["promptResponseCancelled"]["result"]); return
    if text == "failing_searches":
        update("searchToolCall", toolCallId="call_failed")
        update("searchToolCallCompleted", toolCallId="call_failed", status="failed")
        update("searchToolCall", toolCallId="call_running")
        cancelled.wait(10)
        result(request, frames["promptResponseCancelled"]["result"]); return
    if text == "titles":
        for index in range(200):
            if cancelled.is_set():
                result(request, frames["promptResponseCancelled"]["result"]); return
            update("sessionInfoUpdate", title="Auto %d" % index)
            time.sleep(0.002)
        cancelled.wait(10)
        result(request, frames["promptResponseCancelled"]["result"]); return
    if text == "big_thought":
        for index in range(70):
            update("agentThoughtChunk", content={"type": "text", "text": "y" * 1024})
        update("agentMessageChunk", content={"type": "text", "text": "ok"})
        result(request, frames["promptResponseEndTurn"]["result"]); return
    if text == "/compact":
        db = sqlite3.connect(os.path.join(conversations(), SESSION + ".db"))
        db.execute("INSERT INTO steps SELECT COALESCE(MAX(idx), 0) + 1, 23, NULL FROM steps")
        db.commit()
        db.close()
        update("agentMessageChunk", content={"type":"text", "text":"internal compact output"})
        result(request, frames["promptResponseEndTurn"]["result"]); return
    if text == "checkpoint_timeline":
        profile = sys.argv[sys.argv.index("--gemini-dir") + 1]
        store = sys.argv[sys.argv.index("--app-data-dir") + 1]
        db = sqlite3.connect(os.path.join(profile, store, "conversations", SESSION + ".db"))
        update("usageUpdate", used=12000)
        update("agentMessageChunk", content={"type":"text", "text":"before "})
        db.execute("INSERT INTO steps VALUES (11, 23, NULL)")
        db.commit()
        update("usageUpdate", used=2500)
        update("usageUpdate", used=2400)
        for _ in range(500):
            if os.path.exists(LOG + ".checkpoint"):
                break
            time.sleep(0.01)
        update("agentMessageChunk", content={"type":"text", "text":"after"})
        update("usageUpdate", sessionUpdate="future_update", rawPayload="synthetic private data")
        update("usageUpdate", sessionUpdate="future_update", rawPayload="synthetic private data")
        db.execute("INSERT INTO steps VALUES (12, 23, NULL)")
        db.commit()
        db.close()
        result(request, frames["promptResponseEndTurn"]["result"]); return
    if text == "many_tools":
        for index in range(700):
            update("searchToolCall", toolCallId="call_%d" % index)
            update("searchToolCallCompleted", toolCallId="call_%d" % index)
            update("agentMessageChunk", content={"type": "text", "text": "%d " % index})
        result(request, frames["promptResponseEndTurn"]["result"]); return
    update("sessionInfoUpdate", title="Pong Reply")
    update("agentMessageChunk", content={"type": "text", "text": "po"})
    update("agentMessageChunk", content={"type": "text", "text": "ng"})
    result(request, frames["promptResponseEndTurn"]["result"])

threading.Thread(target=reader, daemon=True).start()
while True:
    request = incoming.get()
    if request is None:
        break
    method = request.get("method")
    if "id" not in request or method is None:
        continue
    if method == "initialize":
        result(request, frames["initializeResponse"]["result"])
    elif method == "session/new":
        if MODE == "hang_open" and os.path.exists(LOG + ".discovered"):
            continue
        if MODE == "hang_open":
            open(LOG + ".discovered", "w").close()
        response = json.loads(json.dumps(frames["sessionNewResponse"]["result"]))
        response["sessionId"] = SESSION
        response["configOptions"] = current()
        result(request, response)
        update("availableCommandsUpdate")
    elif method == "session/resume":
        response = {"configOptions": current()}
        if MODE == "different_session":
            response["sessionId"] = "different-session"
        result(request, response)
        update("availableCommandsUpdate")
    elif method == "session/set_config_option":
        option, value = request["params"]["configId"], request["params"]["value"]
        if option == "model" and MODE == "neon_unselected":
            error = json.loads(json.dumps(frames["unknownModelError"]))
            error["id"] = request["id"]
            send(error); continue
        state["model" if option == "model" else "effort"] = value
        result(request, {"configOptions": current()})
    elif method == "session/fork":
        assert request["params"]["sessionId"] == SESSION
        assert request["params"]["mcpServers"] == []
        fork_number += 1
        fork_id = "fork-%d-%d" % (os.getpid(), fork_number)
        os.makedirs(conversations(), exist_ok=True)
        fork = sqlite3.connect(os.path.join(conversations(), fork_id + ".db"), isolation_level=None)
        fork.execute("PRAGMA journal_mode=WAL")
        fork.execute("PRAGMA wal_autocheckpoint=0")
        fork.execute("CREATE TABLE trajectory_meta (cascade_id TEXT)")
        fork.execute("INSERT INTO trajectory_meta VALUES (?)", (SESSION,))
        fork.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        fork.execute("UPDATE trajectory_meta SET cascade_id = ?", (fork_id,))
        forks.append(fork)
        result(request, {"sessionId": fork_id, "configOptions": current()})
    elif method == "session/prompt":
        if request["params"]["sessionId"].startswith("fork-"):
            if MODE == "side_preemption" and "--dangerously-skip-permissions" not in sys.argv:
                continue
            send({"jsonrpc":"2.0", "method":"session/update", "params":{
                "sessionId":request["params"]["sessionId"],
                "update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Side answer"}}
            }})
            result(request, frames["promptResponseEndTurn"]["result"])
            continue
        if request["params"]["prompt"][0]["text"] == "steer hold":
            earlier_prompt = request
        elif request["params"]["prompt"][0]["text"] == "steered prompt":
            result(earlier_prompt, frames["promptResponseEndTurn"]["result"])
        threading.Thread(target=prompt, args=(request,), daemon=True).start()
    elif method == "session/close":
        result(request, {})
"#;

struct Harness {
    _root: tempfile::TempDir,
    root: PathBuf,
    log: PathBuf,
    provider: Arc<Antigravity>,
    events: mpsc::Receiver<AntigravityEvent>,
}

pub(crate) fn fake_agent(root: &Path, mode: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let log = root.join("acp.log");
    let path = root.join("agy");
    std::fs::write(
        &path,
        format!(
            "#!/usr/bin/env python3\nFIXTURE = {FIXTURE:?}\nLOG = {:?}\nMODE = {mode:?}\n{FAKE_AGENT}",
            log.display().to_string()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        match std::process::Command::new(&path).arg("probe").status() {
            Ok(status) => {
                assert!(status.success(), "the fake agent failed its probe");
                return path;
            }
            Err(error)
                if error.raw_os_error() == Some(libc::ETXTBSY)
                    && std::time::Instant::now() < deadline =>
            {
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(error) => panic!("the fake agent cannot run: {error}"),
        }
    }
}

impl Harness {
    async fn start(mode: &str) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        Self::start_in(directory, root, mode).await
    }

    async fn start_in(directory: tempfile::TempDir, root: PathBuf, mode: &str) -> Self {
        Self::start_with(directory, root, mode, None, None).await
    }

    async fn start_with(
        directory: tempfile::TempDir,
        root: PathBuf,
        mode: &str,
        router: Option<Arc<crate::providers::router::Router>>,
        uploads: Option<crate::files::upload::UploadStore>,
    ) -> Self {
        let binary = fake_agent(&root, mode);
        let (sender, events) = mpsc::channel(1024);
        let provider = Antigravity::start(
            AntigravitySettings::for_test(&binary, &root),
            sender,
            crate::agents::mcp::McpTokens::default(),
            None,
            router,
            uploads,
        )
        .await
        .unwrap();
        let harness = Self {
            log: root.join("acp.log"),
            _root: directory,
            root,
            provider,
            events,
        };
        harness.wait_for_discovery().await;
        harness
    }

    async fn restart(self, mode: &str) -> Self {
        self.provider.shutdown().await;
        let Self { _root, root, .. } = self;
        Self::start_in(_root, root, mode).await
    }

    async fn wait_for_discovery(&self) {
        tokio::time::timeout(Duration::from_secs(60), async {
            while self.provider.health()["status"] == "unknown" {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("discovery did not finish");
    }

    async fn thread(&self) -> String {
        let workspace = self.root.join("workspace");
        std::fs::create_dir_all(&workspace).unwrap();
        let started = self
            .provider
            .start_thread(&json!({"model": "antigravity/gemini-4-neon", "cwd": workspace}))
            .await
            .unwrap();
        started["thread"]["id"].as_str().unwrap().to_owned()
    }

    async fn turn(&self, thread: &str, text: &str) -> String {
        let started = self
            .provider
            .start_turn(request(thread, text), |_, _| {})
            .await
            .unwrap();
        started["turn"]["id"].as_str().unwrap().to_owned()
    }

    async fn until_completed(&mut self) -> Vec<Value> {
        let mut seen = Vec::new();
        loop {
            let event = tokio::time::timeout(Duration::from_secs(20), self.events.recv())
                .await
                .expect("turn did not complete")
                .expect("event channel closed");
            if let AntigravityEvent::Notification(message) = event {
                let done = message["method"] == "turn/completed";
                seen.push(message);
                if done {
                    return seen;
                }
            }
        }
    }

    fn requests(&self) -> Vec<Value> {
        let log = std::fs::read_to_string(&self.log).unwrap_or_default();
        let written = log.rfind('\n').map_or(0, |end| end + 1);
        log[..written]
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    fn methods(&self) -> Vec<String> {
        self.requests()
            .iter()
            .filter_map(|request| request["method"].as_str().map(str::to_owned))
            .collect()
    }
}

fn request(thread: &str, text: &str) -> TurnRequest {
    TurnRequest::from_params(&json!({
        "threadId": thread,
        "input": [{"type": "text", "text": text, "text_elements": []}],
        "clientUserMessageId": "client-1",
    }))
    .unwrap()
}

#[test]
fn agy_model_list_compacts_at_the_policy_within_each_router_window() {
    use super::model_list::{entries, install};
    use super::routes::{RouterModel, RouterModels};

    let model = |window_tokens, thinking| RouterModel {
        name: String::new(),
        window_tokens,
        output_tokens: 65536,
        thinking,
        audio: false,
        catalog_audio: false,
    };
    let models = RouterModels::from([
        ("gemini-4-neon".to_owned(), model(1048576, true)),
        ("gemini-3.8-flash".to_owned(), model(200000, true)),
        ("gemini-image".to_owned(), model(65536, false)),
    ]);
    let efforts = ["low", "high"].map(str::to_owned);
    let entry =
        |id: &str, max: u64| json!({"modelId": id, "maxTokens": max, "maxOutputTokens": 65536});
    assert_eq!(
        entries(&models, &efforts, 400000),
        [
            entry("gemini-3.8-flash-low", 200000),
            entry("gemini-3.8-flash-high", 200000),
            entry("gemini-4-neon-low", 465536),
            entry("gemini-4-neon-high", 465536),
            entry("gemini-image", 65536),
        ]
    );
    assert_eq!(
        entries(&models, &[], 400000)[0],
        entry("gemini-3.8-flash", 200000)
    );

    let profile = tempfile::tempdir().unwrap();
    let config = profile.path().join("config/config.json");
    std::fs::create_dir_all(config.parent().unwrap()).unwrap();
    std::fs::write(
        &config,
        r#"{"plugins":{"swarm":{"enabled":true}},"models":{"list":[]}}"#,
    )
    .unwrap();
    install(profile.path(), vec![entry("gemini-4-neon-low", 465536)]).unwrap();
    let written: Value = serde_json::from_slice(&std::fs::read(&config).unwrap()).unwrap();
    assert_eq!(
        written,
        json!({
            "plugins": {"swarm": {"enabled": true}},
            "models": {"list": [entry("gemini-4-neon-low", 465536)]},
        })
    );
}

async fn wait_for_delta(harness: &mut Harness, turn_id: &str) {
    tokio::time::timeout(Duration::from_secs(10), async {
        while let Some(event) = harness.events.recv().await {
            if let AntigravityEvent::Notification(message) = event
                && message["method"] == "item/agentMessage/delta"
                && message["params"]["turnId"] == turn_id
            {
                return;
            }
        }
        panic!("no response delta for {turn_id}");
    })
    .await
    .expect("no response delta before the deadline");
}

#[tokio::test]
async fn dictation_native_and_routed_launches_use_their_own_audio_evidence() {
    use std::os::unix::fs::PermissionsExt;
    use std::sync::atomic::{AtomicUsize, Ordering};

    use axum::{
        Json, Router as HttpRouter,
        extract::Path as RoutePath,
        routing::{get, post},
    };

    use crate::files::upload::UploadStore;
    use crate::providers::dictation::store_fixture;
    use crate::providers::router::{Router, RouterConfig};

    const ROUTED: &str = "gemini-fixture-routed";
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let key = root.join("router-key");
    std::fs::write(&key, "fixture-only-router-key").unwrap();
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
    let config = root.join(".gemini/config");
    std::fs::create_dir_all(&config).unwrap();
    std::fs::write(
        config.join("remotecoder.json"),
        r#"{"autoCompactTokens":400000}"#,
    )
    .unwrap();

    let catalog_reads = Arc::new(AtomicUsize::new(0));
    let reads = Arc::clone(&catalog_reads);
    let app = HttpRouter::new()
        .route("/via/:route/v1beta/models", get(move |RoutePath(route): RoutePath<String>| {
            let reads = Arc::clone(&reads);
            async move {
                let row = |id: &str, input_audio, catalog_audio| json!({
                    "name":format!("models/{id}"),"inputTokenLimit":500000,"outputTokenLimit":65536,
                    "thinking":true,"inputModalities":if input_audio {vec!["text","audio"]} else {vec!["text"]},
                    "catalogInputModalities":if catalog_audio {vec!["audio"]} else {vec![]},
                });
                let models = match route.as_str() {
                    "openrouter" => {
                        reads.fetch_add(1, Ordering::Relaxed);
                        vec![row("gemini-4-neon", false, true), row(ROUTED, false, true)]
                    }
                    "auto" => vec![row(ROUTED, false, false)],
                    "vertex" => vec![row(ROUTED, true, false)],
                    "copilot" => vec![row(ROUTED, false, true)],
                    _ => panic!("unexpected fixture route"),
                };
                Json(json!({"models":models}))
            }
        }))
        .route("/via/:route/fixture/prompt", post(|| async { "ok" }))
        .route("/accounts/thread-routes", get(|| async { Json(json!({
            "route_options":{"gemini":[{"id":"vertex","name":"Vertex"},{"id":"copilot","name":"Copilot"}]}
        })) }));
    let (address, server) = crate::test_support::serve(app).await;
    let router = Arc::new(Router::new(Some(RouterConfig::local_for_test(address, key))).unwrap());
    let uploads = UploadStore::open_in(root.join("uploads")).unwrap();
    let wav: &[u8] = b"RIFF   WAVE";
    let (clip, stored) = store_fixture(&uploads, wav).await;
    let mut harness =
        Harness::start_with(directory, root, "normal", Some(router), Some(uploads)).await;

    let rows = harness.provider.model_rows().await;
    for model in ["gemini-4-neon", ROUTED] {
        let row = rows
            .iter()
            .find(|row| row["id"] == format!("antigravity/{model}"))
            .unwrap();
        assert_eq!(row["dictationInput"], "file");
    }
    for (model, route, expected_mode) in [
        ("gemini-4-neon", "subscription", "file"),
        ("gemini-4-neon", "subscription", "file"),
        (ROUTED, "vertex", "file"),
        (ROUTED, "copilot", "text"),
    ] {
        let started = harness
            .provider
            .start_thread(&json!({
                "model":format!("antigravity/{model}"),"cwd":harness.root
            }))
            .await
            .unwrap();
        let thread = started["thread"]["id"].as_str().unwrap();
        harness
            .provider
            .set_route(thread, Some(route.to_owned()))
            .await
            .unwrap();
        let request = TurnRequest::from_params(&json!({"threadId":thread,"input":[clip]})).unwrap();
        harness
            .provider
            .start_turn(request, |_, _| {})
            .await
            .unwrap();
        let events = harness.until_completed().await;
        assert_eq!(
            events.last().unwrap()["params"]["turn"]["status"],
            "completed",
            "{route}"
        );
        let delivered = events
            .iter()
            .find_map(|event| event.pointer("/params/item/rcDictationDelivery/0/mode"))
            .unwrap();
        assert_eq!(delivered, expected_mode, "{route}");
        let sent = harness
            .requests()
            .into_iter()
            .rev()
            .find(|message| message["method"] == "session/prompt")
            .unwrap();
        let text = sent["params"]["prompt"][0]["text"].as_str().unwrap();
        if expected_mode == "file" {
            assert!(text.contains(stored.path.to_str().unwrap()));
            assert!(!text.contains("private alternate"));
        } else {
            assert_eq!(text, "private alternate");
        }
    }
    assert_eq!(catalog_reads.load(Ordering::Relaxed), 1);
    harness.provider.shutdown().await;
    server.abort();
}

#[tokio::test]
async fn a_requested_auto_route_launches_native_while_quota_remains() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    harness
        .provider
        .set_route(&thread, Some(super::routes::AUTO.into()))
        .await
        .unwrap();
    harness.turn(&thread, "hello").await;
    let events = harness.until_completed().await;
    let terminal = &events.last().unwrap()["params"]["turn"];
    assert_eq!(terminal["status"], "completed");
    assert_eq!(terminal["rcInferenceRoute"]["id"], "subscription");
}

#[tokio::test]
async fn the_host_default_route_persists_and_offers_automatic_first() {
    let harness = Harness::start("normal").await;
    let mut choices = json!({"routes": {}});
    harness.provider.add_thread_routes(&mut choices);
    assert_eq!(choices["gemini_route"], "auto");
    assert_eq!(
        choices["route_options"]["gemini"][0],
        json!({"id": "auto", "name": "Automatic"})
    );
    assert_eq!(choices["route_options"]["gemini"][1]["id"], "subscription");
    harness
        .provider
        .set_default_route("subscription".into())
        .await
        .unwrap();
    let error = harness
        .provider
        .set_default_route("vertex".into())
        .await
        .unwrap_err();
    assert_eq!(error.code, RpcCode::Unavailable);
    let store = super::store::Store::open(harness.root.join("threads"), 0).unwrap();
    assert_eq!(store.default_route(), "subscription");
}

#[tokio::test]
async fn a_steer_records_one_user_item_inside_the_exact_turn() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "steer hold").await;
    wait_for_delta(&mut harness, &turn).await;

    let error = harness
        .provider
        .steer("another-turn", request(&thread, "steered prompt"))
        .await
        .unwrap_err();
    assert!(error.message.contains("not running"));
    let mut input = request(&thread, "steered prompt");
    input.client_id = Some("steer-client".into());
    let result = harness.provider.steer(&turn, input).await.unwrap();
    assert_eq!(result["turnId"], turn);
    let events = harness.until_completed().await;
    let terminal = &events.last().unwrap()["params"]["turn"];
    assert_eq!(terminal["id"], turn);
    assert_eq!(terminal["status"], "completed");
    assert_eq!(
        events
            .iter()
            .filter(|message| message["method"] == "item/completed"
                && message["params"]["item"]["clientId"] == "steer-client")
            .count(),
        1
    );
    let record = harness.provider.snapshot(&thread).await.unwrap();
    assert_eq!(record.turns.len(), 1);
    let items = super::wire::turn_items(&record.turns[0]);
    assert_eq!(
        items
            .iter()
            .map(|item| item["type"].as_str().unwrap())
            .collect::<Vec<_>>(),
        ["userMessage", "agentMessage", "userMessage", "agentMessage"]
    );
    assert_eq!(items[2]["clientId"], "steer-client");
    assert_eq!(items[3]["text"], "steered reply");
}

#[tokio::test]
async fn a_queued_steer_gets_turn_not_running_when_the_turn_ends() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "held flood").await;
    tokio::time::timeout(Duration::from_secs(10), async {
        while !harness
            .methods()
            .iter()
            .any(|method| method == "session/cancel")
        {
            tokio::select! {
                event = harness.events.recv() => assert!(event.is_some()),
                () = tokio::time::sleep(Duration::from_millis(10)) => {}
            }
        }
    })
    .await
    .expect("reply limit did not cancel the native prompt");

    let provider = Arc::clone(&harness.provider);
    let mut steer = std::pin::pin!(provider.steer(&turn, request(&thread, "queued steer")));
    assert!(futures_util::poll!(&mut steer).is_pending());
    std::fs::write(harness.root.join("release"), "").unwrap();

    let events = harness.until_completed().await;
    assert_eq!(events.last().unwrap()["params"]["turn"]["status"], "failed");
    let error = steer.await.unwrap_err();
    assert_eq!(
        error.data,
        crate::rpc::error::RpcData::Kind(crate::rpc::error::ErrorKind::TurnNotRunning {
            thread_id: thread,
            turn_id: Some(turn.clone()),
        })
    );
    assert_eq!(
        harness
            .methods()
            .iter()
            .filter(|method| *method == "session/prompt")
            .count(),
        1
    );
}

#[tokio::test]
async fn planned_restart_before_activity_resumes_the_exact_native_session_with_original_input() {
    for mode in ["normal", "different_session"] {
        let harness = Harness::start("normal").await;
        let thread = harness.thread().await;
        let input = "quiet until cancelled";
        let turn = harness.turn(&thread, input).await;
        tokio::time::timeout(Duration::from_secs(10), async {
            while !harness
                .methods()
                .iter()
                .any(|method| method == "session/prompt")
            {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("native prompt was never sent");

        harness.provider.suspend_for_restart().await;
        assert!(
            harness.provider.snapshot(&thread).await.unwrap().turns[0]
                .steps
                .is_empty()
        );
        assert_eq!(
            harness.provider.pending_restarts(),
            [(thread.clone(), turn.clone())]
        );
        let mut replacement = harness.restart(mode).await;
        let (ready, listening) = tokio::sync::watch::channel(false);
        replacement
            .provider
            .recover_turn(
                thread.clone(),
                &turn,
                SessionContext::default(),
                None,
                listening,
            )
            .await
            .unwrap();
        ready.send_replace(true);
        let events = replacement.until_completed().await;
        let terminal = &events.last().unwrap()["params"]["turn"];
        let record = replacement.provider.snapshot(&thread).await.unwrap();
        assert_eq!(terminal["id"], turn);
        assert_eq!(record.session_id.as_deref(), Some("fake-session"));
        assert_eq!(record.turns.len(), 1);
        assert!(record.turns[0].restart.is_none());
        let requests = replacement.requests();
        assert_eq!(
            requests
                .iter()
                .filter(|request| request["method"] == "session/prompt"
                    && request["params"]["prompt"][0]["text"] == input)
                .count(),
            1
        );
        assert_eq!(
            requests
                .iter()
                .filter(|request| request["method"] == "session/new")
                .count(),
            2,
            "only discovery and the initial conversation may create a native session"
        );
        let continuations = requests
            .iter()
            .filter(|request| {
                request["method"] == "session/prompt"
                    && request["params"]["prompt"][0]["text"]
                        .as_str()
                        .is_some_and(|text| text.starts_with("RemoteCoder recovery notice:"))
            })
            .collect::<Vec<_>>();
        if mode == "normal" {
            assert_eq!(terminal["status"], "completed");
            assert_eq!(record.turns[0].reply, "pong");
            assert_eq!(continuations.len(), 1);
            assert_eq!(continuations[0]["params"]["sessionId"], "fake-session");
            let notice = continuations[0]["params"]["prompt"][0]["text"]
                .as_str()
                .unwrap();
            assert!(notice.ends_with(&format!(
                "Original request (0 attached images, omitted from this continuation):\n{input}"
            )));
        } else {
            assert_eq!(terminal["status"], "interrupted");
            assert!(
                terminal["error"]["message"]
                    .as_str()
                    .unwrap()
                    .contains("different native session")
            );
            assert!(continuations.is_empty());
        }
    }
}

fn methods_of(events: &[Value]) -> Vec<&str> {
    events
        .iter()
        .map(|event| event["method"].as_str().unwrap())
        .collect()
}

#[tokio::test]
async fn the_first_discovery_reads_quota_once_and_publishes_it() {
    let mut harness = Harness::start("normal").await;
    let published = tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            match harness.events.recv().await {
                Some(AntigravityEvent::QuotaChanged) => return true,
                Some(_) => {}
                None => return false,
            }
        }
    })
    .await
    .expect("the quota was never published");
    assert!(
        published,
        "the provider's events closed before the quota was published"
    );
    let quota = &harness.provider.health()["quota"];
    assert_eq!(quota["error"], Value::Null);
    assert_eq!(quota["revision"], 1);
    assert_eq!(
        quota["windows"]
            .as_array()
            .unwrap()
            .iter()
            .map(|window| (
                window["id"].as_str().unwrap(),
                window["usedPercent"].as_f64().unwrap()
            ))
            .collect::<Vec<_>>(),
        [("gemini-weekly", 25.0), ("gemini-5h", 0.0)]
    );
    assert_eq!(
        std::fs::read_to_string(harness.root.join("acp.log.usage")).unwrap(),
        "-p /usage --output-format json --print-timeout 30s\n"
    );
}

#[tokio::test]
async fn a_turn_streams_persists_and_resumes_its_native_session_after_restart() {
    let mut harness = Harness::start("normal").await;
    assert_eq!(harness.provider.health()["plan"], "Google AI Pro");
    let rows = harness.provider.legacy_model_rows();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["id"], "antigravity/gemini-4-neon");
    assert_eq!(rows[0]["model"], "antigravity/gemini-4-neon");
    assert_eq!(rows[0]["displayName"], "Gemini 4 Neon");
    assert_eq!(rows[0]["agentProvider"], "antigravity");
    assert_eq!(
        rows[0]["supportedReasoningEfforts"]
            .as_array()
            .unwrap()
            .iter()
            .map(|effort| effort["reasoningEffort"].as_str().unwrap())
            .collect::<Vec<_>>(),
        ["low", "medium", "high", "xhigh"]
    );

    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "hello").await;
    let events = harness.until_completed().await;
    assert_eq!(
        methods_of(&events),
        [
            "turn/started",
            "item/started",
            "item/completed",
            "thread/name/updated",
            "item/started",
            "item/agentMessage/delta",
            "item/agentMessage/delta",
            "item/completed",
            "turn/completed",
        ]
    );
    assert_eq!(events[2]["params"]["item"]["content"][0]["text"], "hello");
    assert_eq!(events[2]["params"]["item"]["clientId"], "client-1");
    assert_eq!(events[7]["params"]["item"]["text"], "pong");
    assert_eq!(events[8]["params"]["turn"]["status"], "completed");
    assert!(
        events
            .iter()
            .all(|event| event["params"]["threadId"] == thread)
    );

    let prompts: Vec<Value> = harness
        .requests()
        .into_iter()
        .filter(|request| request["method"] == "session/prompt")
        .collect();
    assert_eq!(
        prompts[0]["params"]["prompt"],
        json!([{"type": "text", "text": "hello"}])
    );

    let read = harness
        .provider
        .read_thread(&json!({"threadId": thread, "includeTurns": true}))
        .await
        .unwrap();
    assert_eq!(read["thread"]["name"], "Pong Reply");
    assert_eq!(read["thread"]["modelProvider"], "antigravity");
    let turns = read["thread"]["turns"].as_array().unwrap();
    assert_eq!(turns[0]["id"], turn);
    assert_eq!(turns[0]["items"][1]["text"], "pong");
    let listed = harness
        .provider
        .list_threads(&Value::Null, |_| false)
        .unwrap();
    assert_eq!(listed["data"][0]["id"], thread);

    let mut harness = harness.restart("normal").await;
    let reread = harness
        .provider
        .read_thread(&json!({"threadId": thread, "includeTurns": true}))
        .await
        .unwrap();
    assert_eq!(reread["thread"]["turns"], read["thread"]["turns"]);
    assert_eq!(reread["thread"]["model"], "antigravity/gemini-4-neon");
    harness.turn(&thread, "again").await;
    harness.until_completed().await;
    let resumed: Vec<Value> = harness
        .requests()
        .into_iter()
        .filter(|request| request["method"] == "session/resume")
        .collect();
    assert_eq!(resumed.len(), 2, "discovery and the turn each resume");
    assert!(
        !harness
            .requests()
            .iter()
            .any(|request| request.to_string().contains("antigravity/")),
        "agy only sees its native model id"
    );
    assert!(
        resumed
            .iter()
            .all(|request| request["params"]["sessionId"] == "fake-session")
    );
    assert_eq!(
        harness
            .methods()
            .iter()
            .filter(|method| *method == "session/new")
            .count(),
        2,
        "the restarted discovery reused its saved session"
    );
    assert_eq!(
        std::fs::read_to_string(harness.root.join("discovery-session")).unwrap(),
        "fake-session"
    );
    let items = harness
        .provider
        .items_page(serde_json::from_value(json!({"threadId": thread})).unwrap())
        .await
        .unwrap();
    assert_eq!(items["data"].as_array().unwrap().len(), 4);
}

#[tokio::test]
async fn bare_model_ids_resolve_to_advertised_gemini_rows() {
    let harness = Harness::start("normal").await;
    let started = harness
        .provider
        .start_thread(&json!({"model": "gemini-4-neon"}))
        .await
        .unwrap();
    assert_eq!(started["model"], "antigravity/gemini-4-neon");
    assert_eq!(started["thread"]["model"], "antigravity/gemini-4-neon");
    let flash = harness
        .provider
        .start_thread(&json!({"model": "antigravity/gemini-3.8-flash"}))
        .await
        .unwrap();
    assert_eq!(flash["thread"]["model"], "antigravity/gemini-3.8-flash");
    for other in ["antigravity/gemini-unavailable", "claude-opus-5-5"] {
        assert!(
            harness
                .provider
                .start_thread(&json!({"model": other}))
                .await
                .is_err(),
            "{other} started an Antigravity conversation"
        );
    }
}

#[tokio::test]
async fn stop_while_the_session_opens_never_sends_the_prompt() {
    let mut harness = Harness::start("hang_open").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "hello").await;
    tokio::time::timeout(Duration::from_secs(60), async {
        while harness
            .methods()
            .iter()
            .filter(|method| *method == "session/new")
            .count()
            < 2
        {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the turn's session never started opening");
    harness.provider.interrupt(&thread, &turn).await.unwrap();
    let events = harness.until_completed().await;
    assert_eq!(
        events.last().unwrap()["params"]["turn"]["status"],
        "interrupted"
    );
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(
        !harness
            .methods()
            .iter()
            .any(|method| method == "session/prompt")
    );
    assert!(harness.provider.active_turns().is_empty());
}

#[tokio::test]
async fn stop_mid_stream_cancels_the_prompt_and_keeps_the_partial_reply() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "slow").await;
    loop {
        let Some(AntigravityEvent::Notification(message)) = harness.events.recv().await else {
            continue;
        };
        if message["method"] == "item/agentMessage/delta" {
            break;
        }
    }
    let page = harness
        .provider
        .items_page(serde_json::from_value(json!({"threadId": thread, "limit": 50})).unwrap())
        .await
        .unwrap();
    let running = page["data"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["item"]["type"] == "agentMessage")
        .expect("a running reply is missing from history");
    assert_eq!(running["isComplete"], false);
    assert!(
        running["item"]["text"]
            .as_str()
            .unwrap()
            .starts_with("word0 ")
    );
    let stopped = tokio::time::Instant::now();
    harness.provider.interrupt(&thread, &turn).await.unwrap();
    assert!(stopped.elapsed() < Duration::from_secs(5));
    let events = harness.until_completed().await;
    assert_eq!(
        events.last().unwrap()["params"]["turn"]["status"],
        "interrupted"
    );
    assert!(
        harness
            .methods()
            .iter()
            .any(|method| method == "session/cancel")
    );
    let read = harness
        .provider
        .read_thread(&json!({"threadId": thread, "includeTurns": true}))
        .await
        .unwrap();
    let reply = read["thread"]["turns"][0]["items"][1]["text"]
        .as_str()
        .unwrap();
    assert!(reply.starts_with("word0 "));
    assert!(!reply.contains("word99"));
}

#[tokio::test]
async fn a_leading_slash_is_refused_and_inline_slashes_pass() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    for command in [
        "/compact",
        "  /Schedule every hour",
        "/Users/someone/notes.txt",
    ] {
        let refused = TurnRequest::from_params(&json!({
            "threadId": thread,
            "input": [{"type": "text", "text": command, "text_elements": []}],
        }))
        .err()
        .unwrap();
        assert_eq!(refused.code, RpcCode::InvalidParams, "{command}");
    }
    harness
        .turn(
            &thread,
            "notes live in /Users/someone/notes.txt and say a/b",
        )
        .await;
    let events = harness.until_completed().await;
    assert_eq!(
        events.last().unwrap()["params"]["turn"]["status"],
        "completed"
    );
}

#[tokio::test]
async fn a_call_after_agy_exits_fails_at_once_with_the_reason() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let settings = AntigravitySettings::for_test(&fake_agent(&root, "exit_at_start"), &root);
    let (process, mut events) = super::acp::AcpProcess::spawn(
        &settings,
        "tester",
        &root,
        Path::new("store"),
        None,
        None,
        super::acp::Permissions::Bypass,
    )
    .unwrap();
    while events.recv().await.is_some() {}
    assert!(matches!(
        process.call("initialize", json!({})).await,
        Err(super::acp::AcpError::Closed("process exited"))
    ));
}

#[tokio::test]
async fn a_second_prompt_while_one_runs_is_refused() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "slow").await;
    let busy = harness
        .provider
        .start_turn(request(&thread, "steer"), |_, _| {})
        .await
        .unwrap_err();
    assert_eq!(busy.code, RpcCode::Conflict);
    harness.provider.interrupt(&thread, &turn).await.unwrap();
    harness.until_completed().await;
}

fn settings(thread: &str, effort: &str, service_tier: Value) -> ConversationSettingsUpdate {
    ConversationSettingsUpdate::from_params(json!({
        "threadId": thread,
        "model": "antigravity/gemini-4-neon",
        "effort": effort,
        "serviceTier": service_tier,
        "summary": "detailed",
    }))
    .unwrap()
}

impl Harness {
    fn requested_efforts(&self) -> Vec<String> {
        self.requests()
            .iter()
            .filter(|request| {
                request["method"] == "session/set_config_option"
                    && request["params"]["configId"] == "thought_level"
            })
            .map(|request| request["params"]["value"].as_str().unwrap().to_owned())
            .collect()
    }

    async fn selected_effort(&self, thread: &str) -> String {
        self.provider.snapshot(thread).await.unwrap().effort
    }
}

#[tokio::test]
async fn a_thinking_level_change_reaches_the_next_prompt_and_survives_completion_and_restart() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let idle = harness
        .provider
        .update_settings(settings(&thread, "medium", Value::Null))
        .await
        .unwrap();
    assert_eq!(idle, json!({"status": "applied"}));

    harness.turn(&thread, "slow").await;
    let running = harness
        .provider
        .update_settings(settings(&thread, "low", Value::Null))
        .await
        .unwrap();
    assert_eq!(running, json!({"status": "nextTurn"}));
    assert_eq!(harness.selected_effort(&thread).await, "low");
    harness.until_completed().await;
    assert_eq!(harness.selected_effort(&thread).await, "low");

    let mut harness = harness.restart("normal").await;
    assert_eq!(harness.selected_effort(&thread).await, "low");
    harness.turn(&thread, "hello").await;
    harness.until_completed().await;
    let mut explicit = request(&thread, "hello");
    explicit.effort = Some("xhigh".to_owned());
    harness
        .provider
        .start_turn(explicit, |_, _| {})
        .await
        .unwrap();
    harness.until_completed().await;
    assert_eq!(harness.selected_effort(&thread).await, "xhigh");
    assert_eq!(harness.requested_efforts(), ["medium", "low", "xhigh"]);
}

#[tokio::test]
async fn a_settings_change_outside_neon_is_refused_without_saving() {
    let harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let missing = "antigravity_0b7d4a4e-7c52-4c35-9d55-0e4f7f3a9f10";
    for update in [
        settings(&thread, "max", Value::Null),
        settings(&thread, "low", json!("fast")),
        settings(missing, "low", Value::Null),
    ] {
        let error = harness.provider.update_settings(update).await.unwrap_err();
        assert_eq!(error.code, RpcCode::InvalidParams);
    }
    assert_eq!(harness.selected_effort(&thread).await, "high");
}

#[tokio::test]
async fn an_overlong_reply_stops_the_turn_and_keeps_its_first_mebibyte() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    harness.turn(&thread, "flood").await;
    let events = harness.until_completed().await;
    let streamed: usize = events
        .iter()
        .filter(|event| event["method"] == "item/agentMessage/delta")
        .map(|event| event["params"]["delta"].as_str().unwrap().len())
        .sum();
    assert_eq!(streamed, 1 << 20);
    let done = events.last().unwrap();
    assert_eq!(done["params"]["turn"]["status"], "failed");
    assert!(
        done["params"]["turn"]["error"]
            .to_string()
            .contains("1 MiB")
    );
    assert!(
        harness
            .methods()
            .iter()
            .any(|method| method == "session/cancel")
    );
    let read = harness
        .provider
        .read_thread(&json!({"threadId": thread, "includeTurns": true}))
        .await
        .unwrap();
    let reply = read["thread"]["turns"][0]["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["type"] == "agentMessage")
        .unwrap()["text"]
        .as_str()
        .unwrap()
        .len();
    assert_eq!(reply, 1 << 20);
}

#[test]
fn an_oversized_prompt_is_refused_before_it_reaches_gemini() {
    let refused = TurnRequest::from_params(&json!({
        "threadId": "antigravity_0b7d4a4e-7c52-4c35-9d55-0e4f7f3a9f10",
        "input": [{"type": "text", "text": "x".repeat((256 << 10) + 1), "text_elements": []}],
    }))
    .err()
    .unwrap();
    assert_eq!(refused.code, RpcCode::Capacity);
}

#[tokio::test]
async fn an_ending_that_cannot_be_saved_is_reported_as_a_failure() {
    use std::os::unix::fs::PermissionsExt;
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "slow").await;
    loop {
        let event = tokio::time::timeout(Duration::from_secs(20), harness.events.recv())
            .await
            .unwrap()
            .unwrap();
        if let AntigravityEvent::Notification(message) = event
            && message["method"] == "item/agentMessage/delta"
        {
            break;
        }
    }
    let threads = harness.root.join("threads");
    std::fs::set_permissions(&threads, std::fs::Permissions::from_mode(0o500)).unwrap();
    harness.provider.interrupt(&thread, &turn).await.unwrap();
    let done = harness.until_completed().await.pop().unwrap();
    std::fs::set_permissions(&threads, std::fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!(done["params"]["turn"]["status"], "failed");
    assert!(
        done["params"]["turn"]["error"]
            .to_string()
            .contains("could not save how this response ended")
    );
    let read = harness
        .provider
        .read_thread(&json!({"threadId": thread, "includeTurns": true}))
        .await
        .unwrap();
    assert_eq!(read["thread"]["turns"][0]["status"], "failed");
}

#[tokio::test]
async fn a_rejected_model_selection_fails_with_the_provider_error() {
    let mut harness = Harness::start("neon_unselected").await;
    let thread = harness.thread().await;
    harness.turn(&thread, "hello").await;
    let events = harness.until_completed().await;
    let completed = &events.last().unwrap()["params"]["turn"];
    assert_eq!(completed["status"], "failed");
    assert_eq!(
        completed["error"]["message"],
        "Unknown model ID: gemini-4-neon"
    );
    assert!(
        !harness
            .methods()
            .iter()
            .any(|method| method == "session/prompt")
    );
}

#[test]
fn turn_input_converts_images_and_keeps_app_context_out_of_the_display_text() {
    let image = TurnRequest::from_params(&json!({
        "threadId": "antigravity_00000000-0000-4000-8000-000000000000",
        "input": [{"type": "image", "url": "data:image/png;base64,AA=="}],
        "additionalContext": {"mode": {"kind": "application", "value": "App-provided context."}},
    }))
    .unwrap();
    assert!(image.text.is_empty());
    assert_eq!(
        image.prompt[0],
        json!({"type":"image","mimeType":"image/png","data":"AA=="})
    );
    assert_eq!(
        image.prompt[1]["text"],
        "<remotecoder_note>\nApp-provided context.\n</remotecoder_note>"
    );
}

#[tokio::test]
async fn shutdown_closes_input_so_the_agent_exits_without_being_killed() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let settings = AntigravitySettings::for_test(&fake_agent(&root, "normal"), &root);
    let (process, _events) = super::acp::AcpProcess::spawn(
        &settings,
        "tester",
        &root,
        Path::new("store"),
        None,
        None,
        super::acp::Permissions::Bypass,
    )
    .unwrap();
    process
        .call("initialize", json!({"protocolVersion": 1}))
        .await
        .unwrap()
        .within(Duration::from_secs(10))
        .await
        .unwrap();
    let started = std::time::Instant::now();
    process.shutdown().await;
    assert!(started.elapsed() < Duration::from_secs(1));
}

#[test]
fn publication_enforces_the_store_limits_that_admission_checked_earlier() {
    use super::store::{Store, StoreFull, ThreadRecord};
    let directory = tempfile::tempdir().unwrap();
    let threads = directory.path().join("threads");
    let store = Store::open(threads.clone(), 0).unwrap();
    let record = |id: &str| {
        ThreadRecord::new(
            id.to_owned(),
            "gemini-4-neon".to_owned(),
            "high".to_owned(),
            String::new(),
            0,
        )
    };
    let full = |error: anyhow::Error| error.downcast_ref::<StoreFull>().is_some();
    store.fill_for_test(9_999, 0);
    assert!(store.admit_thread(0).is_ok() && store.admit_thread(0).is_ok());
    store.save(record("antigravity_first")).unwrap();
    assert!(full(store.save(record("antigravity_second")).unwrap_err()));
    assert!(!threads.join("antigravity_second.json").exists());
    store.fill_for_test(0, 1 << 30);
    store.save(record("antigravity_first")).unwrap();
    let mut grown = record("antigravity_first");
    grown.title = Some("grown".to_owned());
    assert!(full(store.save(grown.clone()).unwrap_err()));
    assert!(full(
        store
            .save_selection(grown, None, Some("xhigh"))
            .unwrap_err()
    ));
    assert_eq!(
        store.load("antigravity_first").unwrap().unwrap().effort,
        "high"
    );
}

fn live_items(events: &[Value]) -> Vec<Value> {
    let mut items: Vec<Value> = Vec::new();
    for event in events {
        if event["method"] == "item/completed" && event["params"]["item"]["type"] != "userMessage" {
            items.push(event["params"]["item"].clone());
        }
    }
    items
}

async fn read_items(harness: &Harness, thread: &str) -> Vec<Value> {
    let read = harness
        .provider
        .read_thread(&json!({"threadId": thread, "includeTurns": true}))
        .await
        .unwrap();
    read["thread"]["turns"][0]["items"].as_array().unwrap()[1..].to_vec()
}

fn fixture_thought() -> String {
    let fixture: Value = serde_json::from_str(&std::fs::read_to_string(FIXTURE).unwrap()).unwrap();
    fixture["frames"]["agentThoughtChunk"]["params"]["update"]["content"]["text"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[tokio::test]
async fn thoughts_searches_and_reply_segments_keep_their_order_and_ids_after_restart() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    harness.turn(&thread, "think").await;
    let events = harness.until_completed().await;
    let live = live_items(&events);
    assert_eq!(
        live.iter()
            .map(|item| item["type"].as_str().unwrap())
            .collect::<Vec<_>>(),
        [
            "reasoning",
            "agentMessage",
            "webSearch",
            "reasoning",
            "agentMessage"
        ]
    );
    assert_eq!(live[0]["summary"], json!([fixture_thought()]));
    assert_eq!(live[1]["text"], "Looking it up. ");
    assert_eq!(live[2]["query"], "\"Artemis II launch date NASA\" on Web");
    assert_eq!(
        live[3]["summary"],
        json!(["**Checking**\n\nThe date is confirmed."])
    );
    assert_eq!(live[4]["text"], "Done.");
    let thought_deltas: String = events
        .iter()
        .filter(|event| {
            event["method"] == "item/reasoning/summaryTextDelta"
                && event["params"]["itemId"] == live[0]["id"]
        })
        .map(|event| event["params"]["delta"].as_str().unwrap())
        .collect();
    assert_eq!(thought_deltas, fixture_thought());
    let started: Vec<&Value> = events
        .iter()
        .filter(|event| {
            event["method"] == "item/started" && event["params"]["item"]["type"] != "userMessage"
        })
        .map(|event| &event["params"]["item"]["id"])
        .collect();
    assert_eq!(
        started,
        live.iter().map(|item| &item["id"]).collect::<Vec<_>>()
    );
    let usage = events
        .iter()
        .find(|event| event["method"] == "thread/tokenUsage/updated")
        .unwrap();
    assert_eq!(
        usage["params"]["tokenUsage"],
        json!({"total": {"totalTokens": 9296}, "last": {"totalTokens": 9296}, "modelContextWindow": 1048576})
    );

    assert_eq!(read_items(&harness, &thread).await, live);
    let harness = harness.restart("normal").await;
    assert_eq!(read_items(&harness, &thread).await, live);
    let page = harness
        .provider
        .items_page(serde_json::from_value(json!({"threadId": thread, "limit": 50})).unwrap())
        .await
        .unwrap();
    let entries = page["data"].as_array().unwrap();
    assert_eq!(entries.len(), 6);
    for entry in &entries[1..] {
        assert_eq!(entry["isComplete"], true);
        assert!(entry["startedAtMs"].as_i64().unwrap() <= entry["completedAtMs"].as_i64().unwrap());
    }
}

#[tokio::test]
async fn a_tool_runs_in_the_workspace_and_replays_its_command_and_output() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    harness.turn(&thread, "tool").await;
    let events = harness.until_completed().await;
    let live = live_items(&events);
    assert_eq!(live[0]["type"], "commandExecution");
    assert_eq!(live[0]["command"], "ls -la");
    assert_eq!(live[0]["status"], "completed");
    assert_eq!(live[0]["aggregatedOutput"], "fixture command output");
    assert_eq!(live[0]["exitCode"], 0);
    assert_eq!(live[0]["cwd"], json!(harness.root.join("workspace")));
    assert_eq!(read_items(&harness, &thread).await, live);
    let requests = harness.requests();
    let session = requests
        .iter()
        .find(|request| {
            request["method"] == "session/new"
                && request["params"]["mcpServers"]
                    .as_array()
                    .is_some_and(|servers| !servers.is_empty())
        })
        .unwrap();
    assert_eq!(session["_processCwd"], session["params"]["cwd"]);
    assert_eq!(
        session["params"]["cwd"],
        json!(harness.root.join("workspace"))
    );
    assert_eq!(
        session["params"]["mcpServers"][0]["name"],
        crate::agents::tools::NAMESPACE
    );
    assert!(
        session["_argv"]
            .as_array()
            .unwrap()
            .contains(&json!("--dangerously-skip-permissions"))
    );
    assert!(
        session["_argv"]
            .as_array()
            .unwrap()
            .contains(&json!("--process-per-session"))
    );
    let argv = session["_argv"].as_array().unwrap();
    let store = argv
        .iter()
        .position(|arg| arg == "--app-data-dir")
        .map(|index| &argv[index + 1]);
    assert_eq!(
        store,
        Some(&json!(AntigravitySettings::thread_store(&thread)))
    );
}

#[tokio::test]
async fn stop_closes_the_open_thought_and_fails_the_running_tool() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "slow_tool").await;
    let mut seen = Vec::new();
    loop {
        let Some(AntigravityEvent::Notification(message)) = harness.events.recv().await else {
            continue;
        };
        let tool_started = message["method"] == "item/started"
            && message["params"]["item"]["type"] == "commandExecution";
        seen.push(message);
        if tool_started {
            break;
        }
    }
    harness.provider.interrupt(&thread, &turn).await.unwrap();
    seen.extend(harness.until_completed().await);
    let live = live_items(&seen);
    assert_eq!(
        live.iter()
            .map(|item| item["type"].as_str().unwrap())
            .collect::<Vec<_>>(),
        ["reasoning", "commandExecution"]
    );
    assert_eq!(live[1]["status"], "failed");
    assert_eq!(
        seen.last().unwrap()["params"]["turn"]["status"],
        "interrupted"
    );
    let harness = harness.restart("normal").await;
    assert_eq!(read_items(&harness, &thread).await, live);
}

#[tokio::test]
async fn a_failed_or_stopped_search_never_reads_as_completed() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "failing_searches").await;
    let mut seen = Vec::new();
    let mut started = Vec::new();
    while started.len() < 2 {
        let Some(AntigravityEvent::Notification(message)) = harness.events.recv().await else {
            continue;
        };
        if message["method"] == "item/started" && message["params"]["item"]["type"] == "webSearch" {
            started.push(message["params"]["item"]["id"].clone());
        }
        seen.push(message);
    }
    harness.provider.interrupt(&thread, &turn).await.unwrap();
    seen.extend(harness.until_completed().await);
    let live = live_items(&seen);
    assert!(
        live.iter()
            .all(|item| item["type"] == "webSearch" && item["action"]["status"] == "failed")
    );
    assert_eq!(
        live.iter()
            .map(|item| item["id"].clone())
            .collect::<Vec<_>>(),
        started
    );
    let harness = harness.restart("normal").await;
    assert_eq!(read_items(&harness, &thread).await, live);
}

#[tokio::test]
async fn native_checkpoints_stream_once_in_order_and_reopen_from_history() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let db_dir = harness
        .root
        .join(".gemini")
        .join(AntigravitySettings::thread_store(&thread))
        .join("conversations");
    std::fs::create_dir_all(&db_dir).unwrap();
    let db = rusqlite::Connection::open(db_dir.join("fake-session.db")).unwrap();
    db.execute_batch(
        "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB);
         INSERT INTO steps VALUES (10, 23, NULL);",
    )
    .unwrap();
    drop(db);
    let turn = harness.turn(&thread, "checkpoint_timeline").await;
    let mut frames = Vec::new();
    let mut journal = Vec::new();
    loop {
        match tokio::time::timeout(Duration::from_secs(20), harness.events.recv())
            .await
            .unwrap()
            .unwrap()
        {
            AntigravityEvent::Notification(frame) => {
                let done = frame["method"] == "turn/completed";
                if frame["method"] == "item/completed"
                    && frame["params"]["item"]["id"] == format!("{turn}-checkpoint-11")
                {
                    std::fs::write(harness.root.join("acp.log.checkpoint"), b"").unwrap();
                }
                frames.push(frame);
                if done {
                    break;
                }
            }
            AntigravityEvent::Journal { event, fields } => journal.push((event, fields)),
            _ => {}
        }
    }
    let started = &frames
        .iter()
        .find(|frame| frame["method"] == "turn/started")
        .unwrap()["params"]["turn"];
    let completed = &frames.last().unwrap()["params"]["turn"];
    for wire_turn in [started, completed] {
        assert_eq!(wire_turn["rcTurnDiagnostics"]["model"], "gemini-4-neon");
        assert!(wire_turn.get("model").is_none());
        assert!(wire_turn.get("reasoningEffort").is_none());
    }
    assert!(started["rcTurnDiagnostics"]["effort"].is_null());
    assert_eq!(completed["rcTurnDiagnostics"]["effort"], "high");
    let live = live_items(&frames);
    assert_eq!(
        live.iter()
            .map(|item| item["type"].as_str().unwrap())
            .collect::<Vec<_>>(),
        [
            "agentMessage",
            "contextCompaction",
            "agentMessage",
            "contextCompaction"
        ],
    );
    assert_eq!(live[1]["id"], format!("{turn}-checkpoint-11"));
    assert_eq!(live[3]["id"], format!("{turn}-checkpoint-12"));
    assert_eq!(
        frames.last().unwrap()["params"]["turn"]["rcTurnDiagnostics"]["compactions"],
        2
    );
    assert_eq!(
        journal,
        [
            (
                "antigravity_unhandled_update",
                json!({"update":"available_commands_update","threadId":thread,"turnId":turn})
            ),
            (
                "antigravity_unhandled_update",
                json!({"update":"future_update","threadId":thread,"turnId":turn})
            ),
            (
                "antigravity_unhandled_update_counts",
                json!({"counts":{"available_commands_update":1,"future_update":2},"threadId":thread,"turnId":turn})
            ),
        ]
    );
    let reopened = harness.restart("normal").await;
    assert_eq!(read_items(&reopened, &thread).await, live);
}

#[tokio::test]
async fn thoughts_and_steps_stay_within_their_caps_and_live_matches_saved() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    harness.turn(&thread, "big_thought").await;
    let events = harness.until_completed().await;
    let live = live_items(&events);
    let thought = live[0]["summary"][0].as_str().unwrap();
    assert_eq!(thought.len(), super::store::MAX_THOUGHT_BYTES);
    let deltas: usize = events
        .iter()
        .filter(|event| event["method"] == "item/reasoning/summaryTextDelta")
        .map(|event| event["params"]["delta"].as_str().unwrap().len())
        .sum();
    assert_eq!(deltas, thought.len());
    assert_eq!(read_items(&harness, &thread).await, live);

    let second = harness.thread().await;
    harness.turn(&second, "many_tools").await;
    let events = harness.until_completed().await;
    let live = live_items(&events);
    assert_eq!(
        live.iter()
            .filter(|item| item["type"] == "webSearch")
            .count(),
        700
    );
    let reply: String = live
        .iter()
        .filter(|item| item["type"] == "agentMessage")
        .map(|item| item["text"].as_str().unwrap())
        .collect();
    assert!(reply.starts_with("0 1 ") && reply.ends_with("699 "));
    assert_eq!(read_items(&harness, &second).await, live);
}

#[tokio::test]
async fn a_manual_name_overlapping_gemini_titles_is_the_last_name_published() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "titles").await;
    let mut events = Vec::new();
    while !events
        .iter()
        .any(|event: &Value| event["method"] == "thread/name/updated")
    {
        let event = tokio::time::timeout(Duration::from_secs(20), harness.events.recv())
            .await
            .expect("no Gemini title arrived")
            .expect("event channel closed");
        if let AntigravityEvent::Notification(message) = event {
            events.push(message);
        }
    }
    harness.provider.rename(&thread, "Mine").await.unwrap();
    harness.provider.interrupt(&thread, &turn).await.unwrap();
    events.extend(harness.until_completed().await);
    let names: Vec<&str> = events
        .iter()
        .filter(|event| event["method"] == "thread/name/updated")
        .map(|event| event["params"]["threadName"].as_str().unwrap())
        .collect();
    assert_eq!(names.last(), Some(&"Mine"), "{names:?}");
    let read = harness
        .provider
        .read_thread(&json!({"threadId": thread, "includeTurns": false}))
        .await
        .unwrap();
    assert_eq!(read["thread"]["name"], "Mine");
}

#[tokio::test]
async fn a_manual_name_survives_the_running_turn_and_later_gemini_titles() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    harness.turn(&thread, "slow").await;
    harness
        .provider
        .rename(&thread, "  My name  ")
        .await
        .unwrap();
    let events = harness.until_completed().await;
    assert!(events.iter().any(|event| {
        event["method"] == "thread/name/updated" && event["params"]["threadName"] == "My name"
    }));
    harness.turn(&thread, "pong").await;
    let events = harness.until_completed().await;
    assert!(
        !events
            .iter()
            .any(|event| event["method"] == "thread/name/updated")
    );
    let harness = harness.restart("normal").await;
    let read = harness
        .provider
        .read_thread(&json!({"threadId": thread, "includeTurns": false}))
        .await
        .unwrap();
    assert_eq!(read["thread"]["name"], "My name");
}

#[tokio::test]
async fn vanished_workspace_refuses_without_admitting_or_replacing_the_session() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let first = harness.turn(&thread, "first").await;
    harness.until_completed().await;
    let working_directory = harness.root.join("workspace");
    std::fs::remove_dir(&working_directory).unwrap();

    let error = harness
        .provider
        .start_turn(request(&thread, "second"), |_, _| {
            panic!("missing workspace was admitted")
        })
        .await
        .unwrap_err();
    assert!(error.message.contains("working directory"));
    let history = harness
        .provider
        .read_thread(&json!({"threadId": thread, "includeTurns": true}))
        .await
        .unwrap();
    assert_eq!(history["thread"]["turns"].as_array().unwrap().len(), 1);
    assert_eq!(history["thread"]["turns"][0]["id"], first);

    std::fs::create_dir(&working_directory).unwrap();
    harness.turn(&thread, "third").await;
    harness.until_completed().await;
    assert!(
        harness
            .requests()
            .iter()
            .any(|request| request["method"] == "session/resume"
                && request["params"]["sessionId"] == "fake-session")
    );
}

async fn wait_for_request(harness: &Harness, matches: impl Fn(&Value) -> bool) -> Value {
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            if let Some(request) = harness
                .requests()
                .into_iter()
                .find(|request| matches(request))
            {
                break request;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("fixture did not receive the ACP call")
}

#[tokio::test]
async fn native_fork_uses_its_turn_worker_and_sweeps_only_after_exit() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    harness.turn(&thread, "quiet until cancelled").await;
    let source = wait_for_request(&harness, |request| request["method"] == "session/prompt").await;
    assert_eq!(
        harness
            .provider
            .side_question(&thread, "Side question")
            .await
            .unwrap(),
        "Side answer"
    );
    let fork = wait_for_request(&harness, |request| request["method"] == "session/fork").await;
    assert_eq!(source["_pid"], fork["_pid"]);
    let directory = harness
        .root
        .join(".gemini")
        .join(AntigravitySettings::thread_store(&thread))
        .join("conversations");
    assert_eq!(std::fs::read_dir(&directory).unwrap().count(), 3);
    let active = harness.provider.active_turn_id(&thread).unwrap();
    harness.provider.interrupt(&thread, &active).await.unwrap();
    let events = harness.until_completed().await;
    assert!(
        !events
            .iter()
            .any(|message| message.to_string().contains("Side answer"))
    );
    assert_eq!(std::fs::read_dir(&directory).unwrap().count(), 0);
    assert_eq!(
        harness
            .provider
            .snapshot(&thread)
            .await
            .unwrap()
            .turns
            .len(),
        1
    );
    harness.provider.shutdown().await;
}

#[tokio::test]
async fn a_thread_fork_during_a_turn_carries_changes_still_in_the_write_ahead_log() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    harness.turn(&thread, "quiet until cancelled").await;
    wait_for_request(&harness, |request| request["method"] == "session/prompt").await;
    let forked = harness.provider.fork_thread(&thread).await.unwrap();
    let copy = harness
        .root
        .join(".gemini")
        .join(AntigravitySettings::thread_store(
            forked["thread"]["id"].as_str().unwrap(),
        ))
        .join("conversations");
    let session = std::fs::read_dir(&copy)
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    let identity: String = rusqlite::Connection::open(&session)
        .unwrap()
        .query_row("SELECT cascade_id FROM trajectory_meta", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(
        Some(identity.as_str()),
        session.file_stem().and_then(|name| name.to_str())
    );
    let active = harness.provider.active_turn_id(&thread).unwrap();
    harness.provider.interrupt(&thread, &active).await.unwrap();
    harness.until_completed().await;
    harness.provider.shutdown().await;
}

#[tokio::test]
async fn a_turn_preempts_the_idle_native_fork_and_takes_the_store() {
    let mut harness = Harness::start("side_preemption").await;
    let thread = harness.thread().await;
    harness.turn(&thread, "seed").await;
    harness.until_completed().await;
    let provider = Arc::clone(&harness.provider);
    let id = thread.clone();
    let question = tokio::spawn(async move { provider.side_question(&id, "Side question").await });
    let side = wait_for_request(&harness, |request| {
        request["method"] == "session/prompt"
            && request["params"]["prompt"][0]["text"] == "Side question"
    })
    .await;
    assert!(
        !side["_argv"]
            .as_array()
            .unwrap()
            .iter()
            .any(|arg| arg == "--dangerously-skip-permissions")
    );
    let turn = harness.turn(&thread, "quiet until cancelled").await;
    assert_eq!(question.await.unwrap().unwrap(), "Side answer");
    let requests = harness.requests();
    let forks = requests
        .iter()
        .filter(|request| request["method"] == "session/fork")
        .collect::<Vec<_>>();
    assert_eq!(forks.len(), 2);
    assert_ne!(forks[0]["_pid"], forks[1]["_pid"]);
    harness.provider.interrupt(&thread, &turn).await.unwrap();
    harness.until_completed().await;
    harness.provider.shutdown().await;
}

#[tokio::test]
async fn a_gemini_compaction_grant_is_single_use_and_exact() {
    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let directory = harness
        .root
        .join(".gemini")
        .join(AntigravitySettings::thread_store(&thread))
        .join("conversations");
    std::fs::create_dir_all(&directory).unwrap();
    let db = rusqlite::Connection::open(directory.join("fake-session.db")).unwrap();
    db.execute_batch(
        "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB);",
    )
    .unwrap();
    drop(db);
    let grant = async |harness: &mut Harness| {
        let turn = harness.turn(&thread, "slow").await;
        assert!(harness.provider.request_compaction(&thread, &turn).await);
        harness.until_completed().await;
        turn
    };
    let first = grant(&mut harness).await;
    assert_eq!(
        harness
            .provider
            .start_compaction(&thread, Some("wrong"))
            .await
            .unwrap_err()
            .code,
        RpcCode::Conflict
    );
    assert_eq!(
        harness
            .provider
            .start_compaction(&thread, Some(&first))
            .await
            .unwrap_err()
            .code,
        RpcCode::Conflict
    );

    let second = grant(&mut harness).await;
    harness
        .provider
        .start_compaction(&thread, Some(&second))
        .await
        .unwrap();
    let events = harness.until_completed().await;
    assert_eq!(
        events.last().unwrap()["params"]["turn"]["status"],
        "completed"
    );
    assert_eq!(
        events.last().unwrap()["params"]["turn"]["rcCompaction"],
        true
    );
    assert_eq!(
        live_items(&events)
            .iter()
            .map(|item| item["type"].as_str().unwrap())
            .collect::<Vec<_>>(),
        ["contextCompaction"]
    );
    assert_eq!(
        harness
            .provider
            .start_compaction(&thread, Some(&second))
            .await
            .unwrap_err()
            .code,
        RpcCode::Conflict
    );
    harness.provider.shutdown().await;
}

#[tokio::test]
async fn a_stopped_gemini_queue_pauses_and_an_invalid_start_holds() {
    use crate::providers::queued_messages::QueuedOutcome;

    let mut harness = Harness::start("normal").await;
    let thread = harness.thread().await;
    let turn = harness.turn(&thread, "quiet until cancelled").await;
    wait_for_request(&harness, |request| request["method"] == "session/prompt").await;
    let entry = harness
        .provider
        .queue_add(
            &thread,
            "queued",
            json!([{"type":"text","text":"queued text"}]),
        )
        .await
        .unwrap();
    assert!(
        harness
            .provider
            .queue_ready(&thread)
            .await
            .unwrap()
            .is_none()
    );
    harness.provider.interrupt(&thread, &turn).await.unwrap();
    harness.until_completed().await;
    assert!(
        harness
            .provider
            .queue_ready(&thread)
            .await
            .unwrap()
            .is_none()
    );

    harness
        .provider
        .start_queued_now(&thread, &entry, SessionContext::default())
        .await
        .unwrap();
    harness.until_completed().await;
    assert!(
        harness
            .provider
            .queued_messages(&thread)
            .await
            .unwrap()
            .entries
            .is_empty()
    );

    let entry = harness
        .provider
        .queue_add(
            &thread,
            "bad",
            json!([{"type":"text","text":"queued text"}]),
        )
        .await
        .unwrap();
    std::fs::remove_dir(harness.root.join("workspace")).unwrap();
    let result = harness
        .provider
        .start_next_queued(&thread, &entry, SessionContext::default())
        .await;
    assert!(matches!(
        result,
        QueuedOutcome::Failed { held: Some(_), .. }
    ));
    let queue = harness.provider.queued_messages(&thread).await.unwrap();
    assert!(queue.hold.is_some() && queue.entry("bad").is_some());
    harness.provider.shutdown().await;
}
