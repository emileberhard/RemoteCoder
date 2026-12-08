use std::collections::HashMap;
use std::path::Path;
use std::process::{ExitStatus, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;

use super::AntigravitySettings;

const MAX_LINE_BYTES: usize = 32 * 1024 * 1024;
const EVENT_QUEUE: usize = 1024;
const OUTGOING_QUEUE: usize = 64;
const EXIT_GRACE: Duration = Duration::from_secs(2);
const OPERATOR_ENVIRONMENT: &str = "config/remotecoder-agy.conf";
const GATEWAY_OWNED_SETTING: &str = "AGY_CLI_DISABLE_AUTO_UPDATE";

#[derive(Clone, Copy)]
pub(super) enum Permissions {
    Bypass,
    RejectAll,
}

pub(super) struct AcpEvent {
    pub(super) session_id: String,
    pub(super) update: Value,
}

#[derive(Debug)]
pub(super) enum AcpError {
    Rpc { message: String },
    Closed(&'static str),
    TimedOut(&'static str),
}

impl AcpError {
    pub(super) fn describe(&self) -> String {
        match self {
            AcpError::Rpc { message } => message.clone(),
            AcpError::Closed(reason) => format!("Antigravity stopped unexpectedly ({reason})"),
            AcpError::TimedOut(method) => format!("Antigravity did not answer {method} in time"),
        }
    }
}

type Waiter = oneshot::Sender<Result<Value, AcpError>>;

enum Calls {
    Open(HashMap<u64, Waiter>),
    Closed(&'static str),
}

type Pending = Arc<Mutex<Calls>>;

pub(super) struct AcpProcess {
    child: GroupChild,
    outgoing: Option<mpsc::Sender<Vec<u8>>>,
    pending: Pending,
    next_id: AtomicU64,
    tasks: [JoinHandle<()>; 2],
}

pub(super) struct PendingResponse {
    method: &'static str,
    receiver: oneshot::Receiver<Result<Value, AcpError>>,
}

impl PendingResponse {
    pub(super) async fn response(self) -> Result<Value, AcpError> {
        self.receiver
            .await
            .unwrap_or(Err(AcpError::Closed("connection dropped")))
    }

    pub(super) async fn within(self, limit: Duration) -> Result<Value, AcpError> {
        let method = self.method;
        tokio::time::timeout(limit, self.response())
            .await
            .unwrap_or(Err(AcpError::TimedOut(method)))
    }
}

pub(super) struct RouterEnvironment<'a> {
    pub(super) base: &'a str,
    pub(super) route: &'a str,
    pub(super) key: &'a str,
    pub(super) extra_models: &'a str,
    pub(super) thread: &'a str,
    pub(super) turn: &'a str,
}

impl AcpProcess {
    pub(super) fn spawn(
        settings: &AntigravitySettings,
        account: &str,
        cwd: &Path,
        store: &Path,
        coordination_socket: Option<&Path>,
        inference: Option<RouterEnvironment<'_>>,
        permissions: Permissions,
    ) -> std::io::Result<(Self, mpsc::Receiver<AcpEvent>)> {
        let mut command = agy_command(settings, account);
        command
            .envs(operator_environment(&settings.profile_dir)?)
            .current_dir(cwd)
            .args(["acp", "--process-per-session"])
            .arg("--gemini-dir")
            .arg(&settings.profile_dir)
            .arg("--app-data-dir")
            .arg(store)
            .arg("--disable-telemetry")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped());
        if matches!(permissions, Permissions::Bypass) {
            command.arg("--dangerously-skip-permissions");
        }
        if let Some(socket) = coordination_socket {
            command.env("RC_AGENT_JOB_SOCKET", socket);
        }
        if let Some(inference) = inference {
            command
                .env(
                    "AGY_LLM_GATEWAY_URL",
                    format!("{}/via/{}", inference.base, inference.route),
                )
                .env("AGY_LLM_GATEWAY_API_KEY", inference.key)
                .env("AGY_LLM_GATEWAY_WIRE_PROTOCOL", "genai")
                .env("AGY_LLM_GATEWAY_EXTRA_MODELS", inference.extra_models)
                .env(
                    "AGY_LLM_GATEWAY_HEADERS",
                    super::routes::gateway_headers(inference.thread, inference.turn),
                );
        }
        let mut child = GroupChild::new(command.spawn()?);
        let stdin = child
            .stdin()
            .ok_or_else(|| std::io::Error::other("agy stdin unavailable"))?;
        let stdout = child
            .stdout()
            .ok_or_else(|| std::io::Error::other("agy stdout unavailable"))?;
        let pending: Pending = Arc::new(Mutex::new(Calls::Open(HashMap::new())));
        let (outgoing, outgoing_rx) = mpsc::channel(OUTGOING_QUEUE);
        let (events, events_rx) = mpsc::channel(EVENT_QUEUE);
        let writer = tokio::spawn(write_lines(stdin, outgoing_rx));
        let reader = tokio::spawn(read_lines(
            stdout,
            Arc::clone(&pending),
            outgoing.clone(),
            events,
            permissions,
        ));
        Ok((
            Self {
                child,
                outgoing: Some(outgoing),
                pending,
                next_id: AtomicU64::new(0),
                tasks: [writer, reader],
            },
            events_rx,
        ))
    }

    pub(super) fn process_identity(&self) -> Option<crate::platform::process::ProcessInstance> {
        let pid = self.child.group?.as_raw();
        match crate::platform::process::identify_instance(pid) {
            Ok(identity) => identity,
            Err(error) => {
                tracing::warn!(pid, %error, "Antigravity process identity unavailable");
                None
            }
        }
    }

    pub(super) async fn call(
        &self,
        method: &'static str,
        params: Value,
    ) -> Result<PendingResponse, AcpError> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (sender, receiver) = oneshot::channel();
        match &mut *self.pending.lock().expect("ACP pending map poisoned") {
            Calls::Open(waiters) => {
                waiters.insert(id, sender);
            }
            Calls::Closed(reason) => return Err(AcpError::Closed(reason)),
        }
        let line = json!({"jsonrpc":"2.0","id":id,"method":method,"params":params});
        if let Err(error) = self.send(&line).await {
            if let Calls::Open(waiters) =
                &mut *self.pending.lock().expect("ACP pending map poisoned")
            {
                waiters.remove(&id);
            }
            return Err(error);
        }
        Ok(PendingResponse { method, receiver })
    }

    pub(super) async fn notify(&self, method: &str, params: Value) -> Result<(), AcpError> {
        self.send(&json!({"jsonrpc":"2.0","method":method,"params":params}))
            .await
    }

    async fn send(&self, message: &Value) -> Result<(), AcpError> {
        let mut line = serde_json::to_vec(message).map_err(|_| AcpError::Closed("encode"))?;
        line.push(b'\n');
        let Some(outgoing) = &self.outgoing else {
            return Err(AcpError::Closed("input closed"));
        };
        outgoing
            .send(line)
            .await
            .map_err(|_| AcpError::Closed("input closed"))
    }

    pub(super) async fn shutdown(mut self) {
        self.outgoing = None;
        let [writer, _] = &self.tasks;
        writer.abort();
        if tokio::time::timeout(EXIT_GRACE, self.child.wait())
            .await
            .is_err()
        {
            self.child.kill();
            let _ = self.child.wait().await;
        }
        for task in &self.tasks {
            task.abort();
        }
    }
}

impl Drop for AcpProcess {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
    }
}

pub(super) fn agy_command(settings: &AntigravitySettings, account: &str) -> Command {
    let mut command = Command::new(&settings.binary);
    command
        .current_dir(&settings.native_home)
        .env_clear()
        .envs(crate::providers::child_env::child_env())
        .env("HOME", &settings.native_home)
        .env("USER", account)
        .env("LOGNAME", account)
        .env("TMPDIR", std::env::temp_dir())
        .env(GATEWAY_OWNED_SETTING, "true")
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .process_group(0);
    command
}

fn operator_environment(profile_dir: &Path) -> std::io::Result<Vec<(String, String)>> {
    let path = profile_dir.join(OPERATOR_ENVIRONMENT);
    let text = match std::fs::read_to_string(&path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => {
            return Err(std::io::Error::new(
                error.kind(),
                format!("cannot read {}: {error}", path.display()),
            ));
        }
    };
    parse_operator_environment(&text, &path)
        .map_err(|problem| std::io::Error::new(std::io::ErrorKind::InvalidData, problem))
}

pub(super) fn parse_operator_environment(
    text: &str,
    path: &Path,
) -> Result<Vec<(String, String)>, String> {
    let mut settings: Vec<(String, String)> = Vec::new();
    for (index, line) in text.lines().enumerate() {
        if line.trim().is_empty() || line.starts_with('#') {
            continue;
        }
        let problem = match line.split_once('=') {
            None => "expected NAME=value".to_owned(),
            Some((name, _)) if !is_agy_cli_setting(name) => {
                format!("{name} is not an AGY_CLI_ setting")
            }
            Some((GATEWAY_OWNED_SETTING, _)) => {
                format!("{GATEWAY_OWNED_SETTING} is set by the gateway")
            }
            Some((name, _)) if settings.iter().any(|(seen, _)| seen == name) => {
                format!("{name} is set twice")
            }
            Some((name, value)) => {
                settings.push((name.to_owned(), value.to_owned()));
                continue;
            }
        };
        return Err(format!("{} line {}: {problem}", path.display(), index + 1));
    }
    Ok(settings)
}

fn is_agy_cli_setting(name: &str) -> bool {
    name.strip_prefix("AGY_CLI_").is_some_and(|rest| {
        !rest.is_empty()
            && rest
                .bytes()
                .all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit() || byte == b'_')
    })
}

pub(super) struct GroupChild {
    child: Child,
    group: Option<nix::unistd::Pid>,
    reaped: bool,
}

impl GroupChild {
    pub(super) fn new(child: Child) -> Self {
        let group = child.id().map(|pid| nix::unistd::Pid::from_raw(pid as i32));
        Self {
            child,
            group,
            reaped: false,
        }
    }

    pub(super) fn stdin(&mut self) -> Option<ChildStdin> {
        self.child.stdin.take()
    }

    pub(super) fn stdout(&mut self) -> Option<ChildStdout> {
        self.child.stdout.take()
    }

    pub(super) async fn wait(&mut self) -> std::io::Result<ExitStatus> {
        let status = self.child.wait().await?;
        self.reaped = true;
        Ok(status)
    }

    fn kill(&mut self) {
        if let Some(group) = self.group {
            let _ = nix::sys::signal::killpg(group, nix::sys::signal::Signal::SIGKILL);
        }
        let _ = self.child.start_kill();
    }
}

impl Drop for GroupChild {
    fn drop(&mut self) {
        if !self.reaped {
            self.kill();
        }
    }
}

async fn write_lines(mut stdin: ChildStdin, mut lines: mpsc::Receiver<Vec<u8>>) {
    while let Some(line) = lines.recv().await {
        if stdin.write_all(&line).await.is_err() || stdin.flush().await.is_err() {
            return;
        }
    }
}

async fn read_lines(
    stdout: ChildStdout,
    pending: Pending,
    outgoing: mpsc::Sender<Vec<u8>>,
    events: mpsc::Sender<AcpEvent>,
    permissions: Permissions,
) {
    let reason = read_until_closed(stdout, &pending, &outgoing, &events, permissions).await;
    let calls = std::mem::replace(
        &mut *pending.lock().expect("ACP pending map poisoned"),
        Calls::Closed(reason),
    );
    if let Calls::Open(waiters) = calls {
        for waiter in waiters.into_values() {
            let _ = waiter.send(Err(AcpError::Closed(reason)));
        }
    }
}

async fn read_until_closed(
    stdout: ChildStdout,
    pending: &Pending,
    outgoing: &mpsc::Sender<Vec<u8>>,
    events: &mpsc::Sender<AcpEvent>,
    permissions: Permissions,
) -> &'static str {
    let mut reader = BufReader::new(stdout);
    let mut line = Vec::new();
    loop {
        line.clear();
        match (&mut reader)
            .take(MAX_LINE_BYTES as u64 + 1)
            .read_until(b'\n', &mut line)
            .await
        {
            Ok(0) => return "process exited",
            Ok(_) => {}
            Err(_) => return "output unreadable",
        }
        if line.len() > MAX_LINE_BYTES {
            return "oversized frame";
        }
        let Ok(Value::Object(message)) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        let method = message.get("method").and_then(Value::as_str);
        match (method, message.get("id")) {
            (Some("session/request_permission"), Some(id))
                if matches!(permissions, Permissions::RejectAll) =>
            {
                let params = message.get("params").unwrap_or(&Value::Null);
                let rejected = params["options"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .find(|option| option["kind"] == "reject_once")
                    .and_then(|option| option["optionId"].as_str());
                let outcome = match rejected {
                    Some(option) => json!({"outcome":"selected","optionId":option}),
                    None => json!({"outcome":"cancelled"}),
                };
                if let Some(session_id) = params["sessionId"].as_str()
                    && events
                        .send(AcpEvent {
                            session_id: session_id.to_owned(),
                            update: json!({"sessionUpdate":"permission_request"}),
                        })
                        .await
                        .is_err()
                {
                    return "event consumer stopped";
                }
                let mut bytes = serde_json::to_vec(&json!({
                    "jsonrpc":"2.0","id":id,"result":{"outcome":outcome}
                }))
                .unwrap_or_default();
                bytes.push(b'\n');
                if outgoing.send(bytes).await.is_err() {
                    return "input closed";
                }
            }
            (Some(_), Some(id)) => {
                let reply = json!({"jsonrpc":"2.0","id":id,"error":{
                    "code":-32601,"message":"RemoteCoder does not provide this capability"
                }});
                let mut bytes = serde_json::to_vec(&reply).unwrap_or_default();
                bytes.push(b'\n');
                if outgoing.send(bytes).await.is_err() {
                    return "input closed";
                }
            }
            (Some("session/update"), None) => {
                let Some(params) = message.get("params") else {
                    continue;
                };
                let (Some(session_id), Some(update)) = (
                    params.get("sessionId").and_then(Value::as_str),
                    params.get("update"),
                ) else {
                    continue;
                };
                let event = AcpEvent {
                    session_id: session_id.to_owned(),
                    update: update.clone(),
                };
                if events.send(event).await.is_err() {
                    return "event consumer stopped";
                }
            }
            (Some(_), None) => {}
            (None, Some(id)) => {
                let Some(id) = id.as_u64() else { continue };
                let waiter = match &mut *pending.lock().expect("ACP pending map poisoned") {
                    Calls::Open(waiters) => waiters.remove(&id),
                    Calls::Closed(_) => None,
                };
                let Some(waiter) = waiter else {
                    continue;
                };
                let result = match message.get("error") {
                    Some(error) => Err(AcpError::Rpc {
                        message: error
                            .get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("Antigravity returned an error")
                            .to_owned(),
                    }),
                    None => Ok(message.get("result").cloned().unwrap_or(Value::Null)),
                };
                let _ = waiter.send(result);
            }
            (None, None) => {}
        }
    }
}
