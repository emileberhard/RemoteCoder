use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail, ensure};
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::{Semaphore, SemaphorePermit, watch};

use super::Gateway;
use crate::observability::journal::Journal;
use crate::providers::codex::daemon::CodexAppServer;
use crate::runtime::rpc::RpcClient;
use crate::storage::visual_store::CommandSource;

const PROCESS: &str = "live";
const KEEPALIVE: Duration = Duration::from_secs(5);
const RUN_UNTIL_READ: &str = r#"(exec "$@" </dev/null); code=$?; printf %s "$0"; printf %s "$0" >&2; read -r _; exit "$code""#;
static SLOTS: Semaphore = Semaphore::const_new(32);

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct CommandRequest {
    pub(crate) visual: Option<CommandSource>,
    command: Vec<String>,
    cwd: String,
    timeout_ms: Option<u64>,
}

impl CommandRequest {
    pub(crate) fn validate(&self) -> Result<()> {
        ensure!(
            self.command
                .first()
                .is_some_and(|program| !program.is_empty()),
            "A live command needs a program."
        );
        ensure!(
            self.cwd.starts_with('/'),
            "A live command needs an absolute working directory."
        );
        ensure!(self.timeout_ms != Some(0), "timeoutMs must be positive.");
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum OutputStream {
    Stdout,
    Stderr,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum CommandEvent {
    Alive,
    Output(OutputStream, Vec<u8>),
    Exit(i32),
    Failed(String),
}

#[derive(Debug)]
pub(crate) enum Unavailable {
    Restarting,
    Busy,
    Codex(String),
}

pub(crate) struct CommandRun {
    command: LiveCommand,
    draining: watch::Receiver<bool>,
    record: Record,
    _slot: SemaphorePermit<'static>,
}

struct Record {
    journal: Journal,
    program: String,
    cwd: String,
    started: Instant,
    bytes: usize,
    outcome: Value,
}

impl Drop for Record {
    fn drop(&mut self) {
        self.journal.runtime(
            "live_command",
            json!({
                "program": self.program,
                "cwd": self.cwd,
                "ms": self.started.elapsed().as_millis() as u64,
                "bytes": self.bytes,
                "outcome": self.outcome,
            }),
        );
    }
}

impl Gateway {
    pub(crate) async fn run_live_command(
        self: &Arc<Self>,
        request: CommandRequest,
    ) -> Result<CommandRun, Unavailable> {
        if self.is_draining() {
            return Err(Unavailable::Restarting);
        }
        let slot = SLOTS.try_acquire().map_err(|_| Unavailable::Busy)?;
        let mut record = Record {
            journal: self.journal.clone(),
            program: request.command[0].clone(),
            cwd: request.cwd.clone(),
            started: Instant::now(),
            bytes: 0,
            outcome: json!("stopped"),
        };
        let command = LiveCommand::start(&self.codex, request)
            .await
            .map_err(|error| {
                let message = format!("{error:#}");
                record.outcome = json!({"failed": message});
                Unavailable::Codex(message)
            })?;
        Ok(CommandRun {
            command,
            draining: self.draining.subscribe(),
            record,
            _slot: slot,
        })
    }
}

impl CommandRun {
    pub(crate) async fn next(&mut self) -> CommandEvent {
        let event = tokio::select! {
            _ = self.draining.wait_for(|draining| *draining) => {
                CommandEvent::Failed("The host is restarting.".into())
            }
            event = tokio::time::timeout(KEEPALIVE, self.command.next()) => match event {
                Err(_) => CommandEvent::Alive,
                Ok(Ok(event)) => event,
                Ok(Err(error)) => CommandEvent::Failed(format!("{error:#}")),
            },
        };
        match &event {
            CommandEvent::Alive => {}
            CommandEvent::Output(_, bytes) => self.record.bytes += bytes.len(),
            CommandEvent::Exit(code) => self.record.outcome = json!({"exitCode": code}),
            CommandEvent::Failed(message) => self.record.outcome = json!({"failed": message}),
        }
        event
    }
}

struct LiveCommand {
    rpc: RpcClient,
    request: String,
    stdout: Tail,
    stderr: Tail,
    released: bool,
    exit: Option<i32>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OutputDelta {
    stream: OutputStream,
    delta_base64: String,
}

impl LiveCommand {
    async fn start(codex: &CodexAppServer, request: CommandRequest) -> Result<Self> {
        let marker = format!(
            "{:032x}",
            u128::from(getrandom::u64()?) << 64 | u128::from(getrandom::u64()?)
        );
        let mut command = vec![
            "/bin/sh".to_owned(),
            "-c".to_owned(),
            RUN_UNTIL_READ.to_owned(),
            marker.clone(),
        ];
        command.extend(request.command);
        let mut params = json!({
            "command": command,
            "cwd": request.cwd,
            "processId": PROCESS,
            "streamStdin": true,
            "streamStdoutStderr": true,
            "disableOutputCap": true,
        });
        match request.timeout_ms {
            Some(timeout) => params["timeoutMs"] = json!(timeout),
            None => params["disableTimeout"] = json!(true),
        }
        let mut rpc = RpcClient::connect(codex).await?;
        let request = rpc.send("command/exec", &params).await?;
        Ok(Self {
            rpc,
            request,
            stdout: Tail::new(&marker),
            stderr: Tail::new(&marker),
            released: false,
            exit: None,
        })
    }

    async fn next(&mut self) -> Result<CommandEvent> {
        loop {
            if let Some(code) = self.exit {
                for (stream, tail) in [
                    (OutputStream::Stdout, &mut self.stdout),
                    (OutputStream::Stderr, &mut self.stderr),
                ] {
                    let rest = std::mem::take(&mut tail.held);
                    if !rest.is_empty() {
                        return Ok(CommandEvent::Output(stream, rest));
                    }
                }
                return Ok(CommandEvent::Exit(code));
            }
            if self.stdout.ended && self.stderr.ended && !self.released {
                self.released = true;
                self.rpc
                    .send(
                        "command/exec/write",
                        &json!({"processId": PROCESS, "closeStdin": true}),
                    )
                    .await?;
            }
            let mut message = self.rpc.receive().await?;
            if message["id"] == self.request {
                if let Some(error) = message.get("error") {
                    bail!(
                        "{}",
                        error["message"]
                            .as_str()
                            .unwrap_or("Codex refused the command")
                    );
                }
                let code = message["result"]["exitCode"]
                    .as_i64()
                    .context("Codex reported no exit code")?;
                self.exit = Some(i32::try_from(code)?);
            } else if message["method"] == "command/exec/outputDelta" {
                let delta: OutputDelta = serde_json::from_value(message["params"].take())?;
                let bytes = STANDARD.decode(delta.delta_base64)?;
                let bytes = match delta.stream {
                    OutputStream::Stdout => self.stdout.take(bytes),
                    OutputStream::Stderr => self.stderr.take(bytes),
                };
                if !bytes.is_empty() {
                    return Ok(CommandEvent::Output(delta.stream, bytes));
                }
            }
        }
    }
}

struct Tail {
    marker: Vec<u8>,
    held: Vec<u8>,
    ended: bool,
}

impl Tail {
    fn new(marker: &str) -> Self {
        Self {
            marker: marker.as_bytes().to_vec(),
            held: Vec::new(),
            ended: false,
        }
    }

    fn take(&mut self, bytes: Vec<u8>) -> Vec<u8> {
        if self.ended {
            return Vec::new();
        }
        let mut bytes = [std::mem::take(&mut self.held), bytes].concat();
        if let Some(end) = bytes
            .windows(self.marker.len())
            .position(|window| window == self.marker)
        {
            self.ended = true;
            bytes.truncate(end);
            return bytes;
        }
        let held = (1..self.marker.len())
            .rev()
            .find(|length| bytes.ends_with(&self.marker[..*length]))
            .unwrap_or(0);
        self.held = bytes.split_off(bytes.len() - held);
        bytes
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn output_is_complete_and_its_end_marker_never_reaches_the_reader() {
        let marker = "abcabd";
        for chunks in [
            vec!["hello abcabd"],
            vec!["hello ", "abc", "abd"],
            vec!["hello a", "bcab", "d", "late"],
        ] {
            let mut tail = Tail::new(marker);
            let seen: Vec<u8> = chunks
                .iter()
                .flat_map(|chunk| tail.take(chunk.as_bytes().to_vec()))
                .collect();
            assert_eq!(seen, b"hello ", "{chunks:?}");
            assert!(tail.ended, "{chunks:?}");
        }
        let mut tail = Tail::new(marker);
        assert_eq!(tail.take(b"xabc".to_vec()), b"x");
        assert_eq!(tail.take(b"abcz".to_vec()), b"abcabcz");
        assert_eq!(tail.take(b"ab".to_vec()), b"");
        assert_eq!((tail.held.as_slice(), tail.ended), (&b"ab"[..], false));
    }
}
