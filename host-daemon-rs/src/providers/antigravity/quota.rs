use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::process::Stdio;
use std::sync::{Arc, Once};
use std::time::Duration;

use serde::Serialize;
use serde_json::Value;
use tokio::io::AsyncReadExt;
use tokio::sync::{Notify, mpsc, watch};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use super::acp::{GroupChild, agy_command};
use super::{AntigravityEvent, AntigravitySettings};
use crate::accounts::types::UsageWindow;

const READ_FLOOR: Duration = Duration::from_secs(60);
const WAIT_MIN_SECS: u64 = 600;
const WAIT_SPREAD_SECS: u32 = 300;
const READ_TIMEOUT: Duration = Duration::from_secs(45);
const MAX_OUTPUT_BYTES: u64 = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    Idle,
    Waiting { until: Instant },
    Reading { again: bool },
    Stopped,
}

#[derive(Debug)]
pub(super) enum QuotaEvent {
    Activity,
    Requested,
    Deadline,
    ReadFinished(Result<Vec<UsageWindow>, QuotaError>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum QuotaAction {
    Read,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum QuotaError {
    Launch,
    Exit(Option<i32>),
    TimedOut,
    Unexpected(&'static str),
    RanModelTurn,
}

impl fmt::Display for QuotaError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Launch => formatter.write_str("agy could not start"),
            Self::Exit(Some(code)) => write!(formatter, "agy exited with status {code}"),
            Self::Exit(None) => formatter.write_str("agy was stopped by a signal"),
            Self::TimedOut => formatter.write_str("agy timed out"),
            Self::Unexpected(reason) => write!(formatter, "unexpected /usage output: {reason}"),
            Self::RanModelTurn => {
                formatter.write_str("agy ran a model turn for /usage; quota reads stopped")
            }
        }
    }
}

#[derive(Debug, Clone, Default, Serialize)]
pub(super) struct QuotaSnapshot {
    windows: Option<Vec<UsageWindow>>,
    error: Option<String>,
}

#[derive(Debug)]
pub(super) struct QuotaState {
    phase: Phase,
    windows: Option<Vec<UsageWindow>>,
    error: Option<QuotaError>,
    last_read: Option<Instant>,
}

impl Default for QuotaState {
    fn default() -> Self {
        Self {
            phase: Phase::Idle,
            windows: None,
            error: None,
            last_read: None,
        }
    }
}

impl QuotaState {
    pub(super) fn on(
        &mut self,
        event: QuotaEvent,
        now: Instant,
        wait: Duration,
    ) -> Option<QuotaAction> {
        match (self.phase, event) {
            (Phase::Stopped, _) => None,
            (Phase::Idle, QuotaEvent::Activity) => {
                self.phase = Phase::Waiting { until: now + wait };
                None
            }
            (Phase::Reading { .. }, QuotaEvent::Activity) => {
                self.phase = Phase::Reading { again: true };
                None
            }
            (Phase::Idle | Phase::Waiting { .. }, QuotaEvent::Requested)
                if self
                    .last_read
                    .is_none_or(|read| now.duration_since(read) >= READ_FLOOR) =>
            {
                self.read()
            }
            (Phase::Waiting { .. }, QuotaEvent::Deadline) => self.read(),
            (Phase::Reading { again }, QuotaEvent::ReadFinished(result)) => {
                self.last_read = Some(now);
                match result {
                    Ok(windows) => {
                        self.windows = Some(windows);
                        self.error = None;
                    }
                    Err(QuotaError::RanModelTurn) => {
                        self.error = Some(QuotaError::RanModelTurn);
                        self.phase = Phase::Stopped;
                        return None;
                    }
                    Err(error) => self.error = Some(error),
                }
                self.phase = if again {
                    Phase::Waiting { until: now + wait }
                } else {
                    Phase::Idle
                };
                None
            }
            _ => None,
        }
    }

    fn read(&mut self) -> Option<QuotaAction> {
        self.phase = Phase::Reading { again: false };
        Some(QuotaAction::Read)
    }

    pub(super) fn deadline(&self) -> Option<Instant> {
        match self.phase {
            Phase::Waiting { until } => Some(until),
            _ => None,
        }
    }

    pub(super) fn snapshot(&self) -> QuotaSnapshot {
        QuotaSnapshot {
            windows: self.windows.clone(),
            error: self.error.as_ref().map(ToString::to_string),
        }
    }
}

pub(super) fn wait_for(jitter: u32) -> Duration {
    Duration::from_secs(WAIT_MIN_SECS + u64::from(jitter % (WAIT_SPREAD_SECS + 1)))
}

pub(super) fn parse_usage(stdout: &[u8], observed_at: f64) -> Result<Vec<UsageWindow>, QuotaError> {
    let output: Value =
        serde_json::from_slice(stdout).map_err(|_| QuotaError::Unexpected("not JSON"))?;
    let ran_no_model_turn = output.pointer("/command/name").and_then(Value::as_str)
        == Some("usage")
        && output.get("num_turns").and_then(Value::as_u64) == Some(0)
        && output
            .pointer("/usage/total_tokens")
            .and_then(Value::as_u64)
            == Some(0);
    if !ran_no_model_turn {
        return Err(QuotaError::RanModelTurn);
    }
    if output.get("status").and_then(Value::as_str) != Some("SUCCESS") {
        return Err(QuotaError::Unexpected("status is not SUCCESS"));
    }
    let groups = output
        .pointer("/command/data/groups")
        .and_then(Value::as_array)
        .ok_or(QuotaError::Unexpected("missing groups"))?;
    let mut windows = Vec::new();
    for bucket in groups
        .iter()
        .filter_map(|group| group.get("buckets").and_then(Value::as_array))
        .flatten()
    {
        let Some(id) = bucket
            .get("id")
            .and_then(Value::as_str)
            .filter(|id| id.starts_with("gemini-"))
        else {
            continue;
        };
        let (label, duration_minutes) = match bucket.get("window").and_then(Value::as_str) {
            Some("weekly") => ("Weekly", 10_080),
            Some("5h") => ("5-hour", 300),
            _ => continue,
        };
        let remaining = bucket
            .get("remaining_fraction")
            .and_then(Value::as_f64)
            .filter(|fraction| (0.0..=1.0).contains(fraction))
            .ok_or(QuotaError::Unexpected("invalid remaining_fraction"))?;
        let reset = bucket
            .get("reset_time")
            .and_then(Value::as_str)
            .and_then(|time| crate::time::parse_rfc3339_unix_seconds(time).ok())
            .ok_or(QuotaError::Unexpected("invalid reset_time"))?;
        windows.push(UsageWindow {
            id: id.to_owned(),
            label: label.to_owned(),
            duration_minutes: Some(duration_minutes),
            used_percent: (1.0 - remaining) * 100.0,
            resets_at: (reset > 0.0).then_some(reset),
            model: None,
            observed_at: Some(observed_at),
        });
    }
    if windows.is_empty() {
        return Err(QuotaError::Unexpected("missing gemini buckets"));
    }
    Ok(windows)
}

pub(super) async fn read_usage(
    settings: AntigravitySettings,
    account: String,
) -> Result<Vec<UsageWindow>, QuotaError> {
    let mut command = agy_command(&settings, &account);
    command
        .args([
            "-p",
            "/usage",
            "--output-format",
            "json",
            "--print-timeout",
            "30s",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped());
    let mut child = GroupChild::new(command.spawn().map_err(|_| QuotaError::Launch)?);
    let mut stdout = child.stdout().ok_or(QuotaError::Launch)?;
    let finished = async {
        let mut output = Vec::new();
        (&mut stdout)
            .take(MAX_OUTPUT_BYTES + 1)
            .read_to_end(&mut output)
            .await
            .map_err(|_| QuotaError::Unexpected("unreadable output"))?;
        if output.len() as u64 > MAX_OUTPUT_BYTES {
            return Err(QuotaError::Unexpected("output too large"));
        }
        let status = child
            .wait()
            .await
            .map_err(|_| QuotaError::Unexpected("unreadable exit status"))?;
        Ok((status, output))
    };
    let (status, output) = tokio::time::timeout(READ_TIMEOUT, finished)
        .await
        .map_err(|_| QuotaError::TimedOut)??;
    match parse_usage(&output, crate::time::unix_seconds()) {
        Err(QuotaError::RanModelTurn) => Err(QuotaError::RanModelTurn),
        _ if !status.success() => Err(QuotaError::Exit(status.code())),
        windows => windows,
    }
}

pub(super) struct QuotaHandle {
    activity: Arc<Notify>,
    request: Arc<Notify>,
    startup: Once,
    snapshot: watch::Receiver<QuotaSnapshot>,
}

impl QuotaHandle {
    pub(super) fn activity(&self) {
        self.activity.notify_one();
    }

    pub(super) fn request(&self) {
        self.request.notify_one();
    }

    pub(super) fn request_once(&self) {
        self.startup.call_once(|| self.request.notify_one());
    }

    pub(super) fn snapshot(&self) -> QuotaSnapshot {
        self.snapshot.borrow().clone()
    }
}

type ReadFuture = Pin<Box<dyn Future<Output = Result<Vec<UsageWindow>, QuotaError>> + Send>>;

pub(super) fn spawn_actor(
    tasks: &TaskTracker,
    closing: CancellationToken,
    settings: AntigravitySettings,
    account: String,
    events: mpsc::Sender<AntigravityEvent>,
) -> QuotaHandle {
    let activity = Arc::new(Notify::new());
    let request = Arc::new(Notify::new());
    let (snapshot_tx, snapshot) = watch::channel(QuotaSnapshot::default());
    tasks.spawn({
        let activity = Arc::clone(&activity);
        let request = Arc::clone(&request);
        async move {
            let mut state = QuotaState::default();
            let mut read: Option<ReadFuture> = None;
            loop {
                let event = tokio::select! {
                    biased;
                    () = closing.cancelled() => return,
                    result = finish(&mut read) => {
                        read = None;
                        QuotaEvent::ReadFinished(result)
                    }
                    () = request.notified() => QuotaEvent::Requested,
                    () = activity.notified() => QuotaEvent::Activity,
                    () = sleep_until(state.deadline()) => QuotaEvent::Deadline,
                };
                let finished = matches!(event, QuotaEvent::ReadFinished(_));
                let jitter = getrandom::u32().expect("operating system entropy");
                if state.on(event, Instant::now(), wait_for(jitter)) == Some(QuotaAction::Read) {
                    read = Some(Box::pin(read_usage(settings.clone(), account.clone())));
                }
                if finished {
                    snapshot_tx.send_replace(state.snapshot());
                    let _ = events.send(AntigravityEvent::QuotaChanged).await;
                }
            }
        }
    });
    QuotaHandle {
        activity,
        request,
        startup: Once::new(),
        snapshot,
    }
}

async fn finish(read: &mut Option<ReadFuture>) -> Result<Vec<UsageWindow>, QuotaError> {
    match read {
        Some(read) => read.await,
        None => std::future::pending().await,
    }
}

async fn sleep_until(deadline: Option<Instant>) {
    match deadline {
        Some(deadline) => tokio::time::sleep_until(deadline).await,
        None => std::future::pending().await,
    }
}

