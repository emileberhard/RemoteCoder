use super::{HostPaths, ScopedRequest, scoped};
use crate::agents::jobs::store::waits::{LOG_LIMIT, Outcome, directory};
use crate::storage::private_state::{self, Creation};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::ffi::OsString;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::process::ExitStatusExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

pub(super) fn launch(command: Vec<OsString>) -> Result<Value> {
    let mut runner = Command::new(std::env::current_exe()?)
        .args(["agent", "wait-runner", "--"])
        .args(command)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut line = String::new();
    let pipe = runner.stdout.take().context("missing runner handshake")?;
    if BufReader::new(pipe).read_line(&mut line)? == 0 {
        let status = runner.wait()?;
        bail!("Runner exited without a receipt ({status}). Check agent waits before retrying");
    }
    let reply: Value = serde_json::from_str(&line)?;
    if let Some(reason) = reply["error"].as_str() {
        runner.wait()?;
        bail!("{reason}");
    }
    Ok(reply)
}

pub(super) async fn run(command: Vec<OsString>) -> Result<()> {
    let result = start(command).await;
    if let Err(error) = &result {
        println!("{}", json!({"error": format!("{error:#}")}));
    }
    result
}

async fn start(command: Vec<OsString>) -> Result<()> {
    nix::unistd::setsid()?;
    let program = Path::new(&command[0]);
    let label = program
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("command")
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || "-_.".contains(*c))
        .take(80)
        .collect::<String>();
    let root = HostPaths::from_env()?.state("agent-jobs/v1");
    let reply = scoped(ScopedRequest::RegisterWait { label }).await?;
    let dir = directory(&root, reply["id"].as_str().context("missing wait ID")?)?;
    let path = dir.join("output.log");
    ensure!(
        reply["log"].as_str() == path.to_str(),
        "runner and gateway state directories differ"
    );
    let child = spawn(program, &command[1..], &path);
    let _ = writeln!(std::io::stdout().lock(), "{reply}");
    let outcome = match child {
        Err(_) => Outcome::LaunchFailed,
        Ok((mut child, reader, log)) => {
            let (send, done) = std::sync::mpsc::channel();
            std::thread::spawn(move || {
                let _ = send.send(capture(reader, log).unwrap_or(false));
            });
            let status = child.wait()?;
            let log_complete = done.recv_timeout(Duration::from_secs(2)).unwrap_or(false);
            match status.code() {
                Some(code) => Outcome::Exited { code, log_complete },
                None => Outcome::Signalled {
                    signal: status.signal().context("no exit signal")?,
                    log_complete,
                },
            }
        }
    };
    ensure!(
        private_state::create_new(&dir.join("result.json"), &serde_json::to_vec(&outcome)?)?
            == Creation::Created,
        "wait already has a result"
    );
    Ok(())
}

fn spawn(
    program: &Path,
    args: &[OsString],
    path: &Path,
) -> Result<(std::process::Child, std::io::PipeReader, std::fs::File)> {
    let mut log = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(path)?;
    let (reader, writer) = std::io::pipe()?;
    let child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(writer.try_clone()?)
        .stderr(writer)
        .spawn()
        .inspect_err(|error| {
            let _ = writeln!(log, "{error}");
        })?;
    Ok((child, reader, log))
}

fn capture(mut reader: impl Read, mut log: std::fs::File) -> Result<bool> {
    let mut tail = std::collections::VecDeque::new();
    let mut buffer = [0; 16 * 1024];
    let mut total = 0usize;
    let half = LOG_LIMIT as usize / 2;
    let mut written = Ok(());
    loop {
        let n = reader.read(&mut buffer)?;
        if n == 0 {
            break;
        }
        let head = half.saturating_sub(total).min(n);
        if written.is_ok() && head > 0 {
            written = log.write_all(&buffer[..head]);
        }
        total += n;
        tail.drain(..(tail.len() + n - head).saturating_sub(half));
        tail.extend(buffer[head..n].iter().copied());
    }
    written?;
    log.write_all(tail.make_contiguous())?;
    log.sync_all()?;
    Ok(total <= LOG_LIMIT as usize)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn large_log_keeps_the_failure_at_the_end() {
        let mut output = vec![b'a'; LOG_LIMIT as usize + 12];
        output.extend_from_slice(b"failure");
        let file = tempfile::NamedTempFile::new().unwrap();
        assert!(!capture(&output[..], file.reopen().unwrap()).unwrap());
        let bytes = std::fs::read(file.path()).unwrap();
        assert_eq!(bytes.len() as u64, LOG_LIMIT);
        assert!(bytes.ends_with(b"failure"));
    }
}
