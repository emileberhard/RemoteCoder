use std::fmt;
use std::fs::{self, OpenOptions};
use std::future::Future;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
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
use crate::storage::private_state;

const READ_FLOOR: Duration = Duration::from_secs(60);
const WAIT_MIN_SECS: u64 = 600;
const WAIT_SPREAD_SECS: u32 = 300;
const READ_TIMEOUT: Duration = Duration::from_secs(45);
const MAX_OUTPUT_BYTES: u64 = 64 * 1024;
const READINGS_FILE: &str = "quota-readings.jsonl";
const READINGS_MAX_BYTES: u64 = 1 << 20;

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
    Immediate,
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
            Self::Unexpected(reason) => {
                write!(formatter, "unexpected agy account command output: {reason}")
            }
            Self::RanModelTurn => formatter
                .write_str("agy ran a model turn for an account command; quota reads stopped"),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize)]
pub(super) struct QuotaSnapshot {
    pub(super) windows: Option<Vec<UsageWindow>>,
    pub(super) error: Option<String>,
    pub(super) revision: u64,
    #[serde(skip)]
    pub(super) started_at: Option<Instant>,
}

#[derive(Debug)]
pub(super) struct QuotaState {
    phase: Phase,
    windows: Option<Vec<UsageWindow>>,
    error: Option<QuotaError>,
    last_read: Option<Instant>,
    revision: u64,
}

impl Default for QuotaState {
    fn default() -> Self {
        Self {
            phase: Phase::Idle,
            windows: None,
            error: None,
            last_read: None,
            revision: 0,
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
            (Phase::Reading { .. }, QuotaEvent::Immediate) => None,
            (_, QuotaEvent::Immediate) => self.read(),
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
                self.revision += 1;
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
            revision: self.revision,
            started_at: None,
        }
    }
}

pub(super) fn wait_for(jitter: u32) -> Duration {
    Duration::from_secs(WAIT_MIN_SECS + u64::from(jitter % (WAIT_SPREAD_SECS + 1)))
}

pub(super) fn parse_usage(
    stdout: &[u8],
    exit_code: Option<i32>,
    observed_at: f64,
) -> Result<Vec<UsageWindow>, QuotaError> {
    let output = command_data("usage", stdout, exit_code)?;
    let groups = output
        .get("groups")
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
        let resets_at = match bucket.get("reset_time") {
            None | Some(Value::Null) => None,
            Some(Value::String(time)) => Some(
                crate::time::parse_rfc3339_unix_seconds(time)
                    .map_err(|_| QuotaError::Unexpected("invalid reset_time"))?,
            )
            .filter(|reset| *reset > 0.0),
            Some(_) => return Err(QuotaError::Unexpected("invalid reset_time")),
        };
        windows.push(UsageWindow {
            id: id.to_owned(),
            label: label.to_owned(),
            duration_minutes: Some(duration_minutes),
            used_percent: (1.0 - remaining) * 100.0,
            resets_at,
            model: None,
            observed_at: Some(observed_at),
        });
    }
    if windows.is_empty() {
        return Err(QuotaError::Unexpected("missing gemini buckets"));
    }
    Ok(windows)
}

fn command_data(name: &str, stdout: &[u8], exit_code: Option<i32>) -> Result<Value, QuotaError> {
    let output = serde_json::from_slice::<Value>(stdout).ok();
    if output
        .as_ref()
        .is_some_and(|output| shows_a_model_turn(output, name))
    {
        return Err(QuotaError::RanModelTurn);
    }
    if exit_code != Some(0) {
        return Err(QuotaError::Exit(exit_code));
    }
    let output = output.ok_or(QuotaError::Unexpected("not JSON"))?;
    if output.get("status").and_then(Value::as_str) != Some("SUCCESS") {
        return Err(QuotaError::Unexpected("status is not SUCCESS"));
    }
    if !proves_no_model_turn(&output, name) {
        return Err(QuotaError::RanModelTurn);
    }
    output
        .pointer("/command/data")
        .cloned()
        .ok_or(QuotaError::Unexpected("missing command data"))
}

fn shows_a_model_turn(output: &Value, name: &str) -> bool {
    let present = |pointer| output.pointer(pointer).filter(|value| !value.is_null());
    let nonzero = |pointer| present(pointer).is_some_and(|count| count.as_u64() != Some(0));
    nonzero("/num_turns")
        || nonzero("/usage/total_tokens")
        || present("/command/name").is_some_and(|value| value.as_str() != Some(name))
}

fn proves_no_model_turn(output: &Value, name: &str) -> bool {
    output.pointer("/command/name").and_then(Value::as_str) == Some(name)
        && output.get("num_turns").and_then(Value::as_u64) == Some(0)
        && output
            .pointer("/usage/total_tokens")
            .and_then(Value::as_u64)
            == Some(0)
}

async fn read_command(
    settings: &AntigravitySettings,
    account: &str,
    command_name: &str,
) -> Result<(Option<i32>, Vec<u8>), QuotaError> {
    let mut command = agy_command(settings, account);
    command
        .args([
            "-p",
            command_name,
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
    Ok((status.code(), output))
}

pub(super) async fn read_usage(
    settings: AntigravitySettings,
    account: String,
) -> Result<Vec<UsageWindow>, QuotaError> {
    let (status, output) = read_command(&settings, &account, "/usage").await?;
    parse_usage(&output, status, crate::time::unix_seconds())
}

pub(super) struct QuotaHandle {
    activity: Arc<Notify>,
    request: Arc<Notify>,
    manual: Arc<Notify>,
    exhausted: Arc<Notify>,
    exhausted_revision: AtomicU64,
    startup: Once,
    snapshot: watch::Receiver<QuotaSnapshot>,
}

impl QuotaHandle {
    pub(super) fn activity(&self) {
        self.activity.notify_one();
    }

    pub(super) async fn check_now(&self) -> bool {
        let since = Instant::now();
        let mut snapshot = self.snapshot.clone();
        self.manual.notify_one();
        matches!(
            tokio::time::timeout(
                READ_TIMEOUT * 2,
                snapshot.wait_for(|value| value.started_at.is_some_and(|start| start >= since))
            )
            .await,
            Ok(Ok(_))
        )
    }

    pub(super) fn request(&self) {
        self.request.notify_one();
    }

    pub(super) fn request_once(&self) {
        self.startup.call_once(|| self.request.notify_one());
    }

    pub(super) fn exhausted(&self) {
        self.exhausted_revision
            .fetch_max(self.snapshot.borrow().revision + 1, Ordering::Release);
        self.exhausted.notify_one();
    }

    pub(super) fn refresh_pending(&self, revision: u64) -> bool {
        revision < self.exhausted_revision.load(Ordering::Acquire)
    }

    pub(super) async fn refresh(&self, revision: u64) -> QuotaSnapshot {
        let mut snapshot = self.snapshot.clone();
        self.request();
        let _ = tokio::time::timeout(
            READ_TIMEOUT * 2,
            snapshot.wait_for(|value| value.revision != revision),
        )
        .await;
        snapshot.borrow().clone()
    }

    pub(super) fn snapshot(&self) -> QuotaSnapshot {
        self.snapshot.borrow().clone()
    }
}

type ReadingKey = Vec<(String, u64, Option<u64>)>;

struct ReadingLog {
    path: PathBuf,
    last: Option<ReadingKey>,
}

impl ReadingLog {
    fn new(state_dir: &Path) -> Self {
        Self {
            path: state_dir.join(READINGS_FILE),
            last: None,
        }
    }

    fn record(&mut self, windows: &[UsageWindow]) {
        let key: ReadingKey = windows
            .iter()
            .map(|window| {
                (
                    window.id.clone(),
                    window.used_percent.to_bits(),
                    window.resets_at.map(f64::to_bits),
                )
            })
            .collect();
        if self.last.as_ref() == Some(&key) {
            return;
        }
        match self.append(windows) {
            Ok(()) => self.last = Some(key),
            Err(error) => tracing::warn!(
                path = %self.path.display(),
                error = %format!("{error:#}"),
                "Gemini quota reading not recorded"
            ),
        }
    }

    fn append(&self, windows: &[UsageWindow]) -> anyhow::Result<()> {
        let mut line = serde_json::to_vec(windows)?;
        line.push(b'\n');
        let mut file = OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(&self.path)?;
        file.write_all(&line)?;
        if file.metadata()?.len() > READINGS_MAX_BYTES {
            let contents = fs::read(&self.path)?;
            private_state::replace(&self.path, newest_lines(&contents, READINGS_MAX_BYTES / 2))?;
        }
        Ok(())
    }
}

fn newest_lines(contents: &[u8], budget: u64) -> &[u8] {
    let start = contents
        .len()
        .saturating_sub(usize::try_from(budget).unwrap_or(usize::MAX));
    if start == 0 {
        return contents;
    }
    contents[start..]
        .iter()
        .position(|byte| *byte == b'\n')
        .map_or(&[][..], |newline| &contents[start + newline + 1..])
}

type ReadResult = Result<Vec<UsageWindow>, QuotaError>;
type ReadFuture = Pin<Box<dyn Future<Output = ReadResult> + Send>>;

pub(super) fn spawn_actor(
    tasks: &TaskTracker,
    closing: CancellationToken,
    settings: AntigravitySettings,
    account: String,
    events: mpsc::Sender<AntigravityEvent>,
) -> QuotaHandle {
    let activity = Arc::new(Notify::new());
    let request = Arc::new(Notify::new());
    let manual = Arc::new(Notify::new());
    let exhausted = Arc::new(Notify::new());
    let (snapshot_tx, snapshot) = watch::channel(QuotaSnapshot::default());
    tasks.spawn({
        let activity = Arc::clone(&activity);
        let request = Arc::clone(&request);
        let manual = Arc::clone(&manual);
        let exhausted = Arc::clone(&exhausted);
        async move {
            let mut state = QuotaState::default();
            let mut read: Option<ReadFuture> = None;
            let mut started_at = None;
            let mut readings = ReadingLog::new(&settings.state_dir);
            loop {
                let event = tokio::select! {
                    biased;
                    () = closing.cancelled() => return,
                    result = finish(&mut read) => {
                        read = None;
                        if let Ok(windows) = &result {
                            readings.record(windows);
                        }
                        QuotaEvent::ReadFinished(result)
                    }
                    () = exhausted.notified() => QuotaEvent::Immediate,
                    () = manual.notified(), if read.is_none() => QuotaEvent::Immediate,
                    () = request.notified() => QuotaEvent::Requested,
                    () = sleep_until(state.deadline()) => QuotaEvent::Deadline,
                    () = activity.notified() => QuotaEvent::Activity,
                };
                let finished = matches!(event, QuotaEvent::ReadFinished(..));
                let jitter = getrandom::u32().expect("operating system entropy");
                if state.on(event, Instant::now(), wait_for(jitter)) == Some(QuotaAction::Read) {
                    started_at = Some(Instant::now());
                    read = Some(Box::pin(read_usage(settings.clone(), account.clone())));
                }
                if finished {
                    snapshot_tx.send_replace(QuotaSnapshot {
                        started_at,
                        ..state.snapshot()
                    });
                    tokio::select! {
                        biased;
                        () = closing.cancelled() => return,
                        _ = events.send(AntigravityEvent::QuotaChanged) => {}
                    }
                    if state.phase == Phase::Stopped {
                        return;
                    }
                }
            }
        }
    });
    QuotaHandle {
        activity,
        request,
        manual,
        exhausted,
        exhausted_revision: AtomicU64::new(0),
        startup: Once::new(),
        snapshot,
    }
}

async fn finish(read: &mut Option<ReadFuture>) -> ReadResult {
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

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    const WAIT: Duration = Duration::from_secs(700);

    #[tokio::test]
    async fn manual_check_waits_for_a_read_started_after_the_request() {
        let (tx, snapshot) = watch::channel(QuotaSnapshot::default());
        let handle = QuotaHandle {
            activity: Arc::default(),
            request: Arc::default(),
            manual: Arc::default(),
            exhausted: Arc::default(),
            exhausted_revision: AtomicU64::default(),
            startup: Once::new(),
            snapshot,
        };
        let check = handle.check_now();
        tokio::pin!(check);
        tokio::select! {
            _ = handle.manual.notified() => {}
            _ = &mut check => panic!("check returned before the read"),
        }
        tx.send_modify(|value| value.started_at = Some(Instant::now() - READ_FLOOR));
        tokio::select! {
            biased;
            _ = &mut check => panic!("older read satisfied a manual check"),
            _ = std::future::ready(()) => {}
        }
        tx.send_modify(|value| value.started_at = Some(Instant::now()));
        assert!(check.await);
    }

    fn weekly(used_percent: f64, observed_at: f64) -> Vec<UsageWindow> {
        vec![UsageWindow {
            id: "gemini-weekly".to_owned(),
            label: "Weekly".to_owned(),
            duration_minutes: Some(10_080),
            used_percent,
            resets_at: Some(1_797_115_720.0),
            model: None,
            observed_at: Some(observed_at),
        }]
    }

    #[test]
    fn readings_are_recorded_when_they_change() {
        let dir = tempfile::tempdir().expect("temporary directory");
        let mut log = ReadingLog::new(dir.path());
        log.record(&weekly(2.0, 100.0));
        log.record(&weekly(2.0, 200.0));
        log.record(&weekly(5.75, 300.0));
        let contents = fs::read_to_string(dir.path().join(READINGS_FILE)).expect("readings");
        let recorded: Vec<(f64, f64)> = contents
            .lines()
            .map(|line| {
                let windows: Vec<UsageWindow> = serde_json::from_str(line).expect("reading");
                (
                    windows[0].used_percent,
                    windows[0].observed_at.expect("observed"),
                )
            })
            .collect();
        assert_eq!(recorded, [(2.0, 100.0), (5.75, 300.0)]);
    }

    #[test]
    fn trimming_keeps_whole_newest_lines() {
        assert_eq!(newest_lines(b"aaa\nbbb\nccc\n", 5), b"ccc\n");
        assert_eq!(newest_lines(b"aaa\nbbb\n", 64), b"aaa\nbbb\n");
        assert_eq!(newest_lines(b"aaaaaaaa\n", 4), b"");
    }

    fn usage(changes: impl FnOnce(&mut Value)) -> Vec<u8> {
        let mut output = json!({
            "conversation_id": "", "status": "SUCCESS", "num_turns": 0, "duration_seconds": 0,
            "usage": {"input_tokens": 0, "output_tokens": 0, "thinking_tokens": 0,
                "cache_read_tokens": 0, "total_tokens": 0},
            "command": {"name": "usage", "data": {"groups": [
                {"name": "Gemini Models", "buckets": [
                    {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly",
                        "remaining_fraction": 0.9828372001647949, "reset_time": "2026-12-06T21:55:19Z"},
                    {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h",
                        "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"}]},
                {"name": "Claude and GPT models", "buckets": [
                    {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly",
                        "remaining_fraction": 0.5, "reset_time": "2026-12-01T00:00:00Z"}]}]}},
        });
        changes(&mut output);
        serde_json::to_vec(&output).unwrap()
    }

    fn window() -> UsageWindow {
        parse_usage(&usage(|_| {}), Some(0), 1.0).unwrap().remove(0)
    }

    fn reading(state: &mut QuotaState, now: Instant) {
        state.phase = Phase::Reading { again: false };
        state.last_read = Some(now - READ_FLOOR * 10);
    }

    #[test]
    fn activity_starts_one_wait_and_its_deadline_reads() {
        let now = Instant::now();
        let mut state = QuotaState::default();
        assert_eq!(state.on(QuotaEvent::Activity, now, WAIT), None);
        assert_eq!(state.deadline(), Some(now + WAIT));
        let later = now + Duration::from_secs(5);
        assert_eq!(state.on(QuotaEvent::Activity, later, WAIT * 2), None);
        assert_eq!(state.deadline(), Some(now + WAIT));
        assert_eq!(
            state.on(QuotaEvent::Deadline, now + WAIT, WAIT),
            Some(QuotaAction::Read)
        );
        assert_eq!(state.phase, Phase::Reading { again: false });
        assert_eq!(state.deadline(), None);
    }

    #[test]
    fn activity_during_a_read_leaves_one_trailing_wait() {
        let now = Instant::now();
        let mut state = QuotaState::default();
        reading(&mut state, now);
        assert_eq!(state.on(QuotaEvent::Activity, now, WAIT), None);
        let done = now + Duration::from_secs(2);
        assert_eq!(
            state.on(QuotaEvent::ReadFinished(Ok(vec![window()])), done, WAIT),
            None
        );
        assert_eq!(state.deadline(), Some(done + WAIT));
        let mut quiet = QuotaState::default();
        reading(&mut quiet, now);
        quiet.on(QuotaEvent::ReadFinished(Ok(vec![window()])), done, WAIT);
        assert_eq!(quiet.phase, Phase::Idle);
    }

    #[test]
    fn a_request_reads_at_once_outside_the_floor_and_is_a_no_op_inside_it() {
        let now = Instant::now();
        let mut idle = QuotaState::default();
        assert_eq!(
            idle.on(QuotaEvent::Requested, now, WAIT),
            Some(QuotaAction::Read)
        );
        idle.on(QuotaEvent::ReadFinished(Ok(vec![window()])), now, WAIT);
        let inside = now + READ_FLOOR - Duration::from_secs(1);
        assert_eq!(idle.on(QuotaEvent::Requested, inside, WAIT), None);
        assert_eq!(idle.phase, Phase::Idle);
        idle.on(QuotaEvent::Activity, inside, WAIT);
        assert_eq!(idle.on(QuotaEvent::Requested, inside, WAIT), None);
        assert_eq!(idle.deadline(), Some(inside + WAIT));
        assert_eq!(
            idle.on(QuotaEvent::Requested, now + READ_FLOOR, WAIT),
            Some(QuotaAction::Read)
        );
        assert_eq!(idle.on(QuotaEvent::Requested, now + READ_FLOOR, WAIT), None);
    }

    #[test]
    fn a_failed_read_keeps_the_last_windows_and_counts_for_the_floor() {
        let now = Instant::now();
        let mut state = QuotaState::default();
        reading(&mut state, now);
        state.on(QuotaEvent::ReadFinished(Ok(vec![window()])), now, WAIT);
        let failed = now + READ_FLOOR * 2;
        state.on(QuotaEvent::Requested, failed, WAIT);
        state.on(
            QuotaEvent::ReadFinished(Err(QuotaError::Exit(Some(1)))),
            failed,
            WAIT,
        );
        let snapshot = serde_json::to_value(state.snapshot()).unwrap();
        assert_eq!(snapshot["windows"][0]["id"], "gemini-weekly");
        assert_eq!(snapshot["error"], "agy exited with status 1");
        assert_eq!(snapshot["revision"], 2);
        assert_eq!(state.on(QuotaEvent::Requested, failed, WAIT), None);
    }

    #[test]
    fn a_model_turn_stops_every_later_read() {
        let now = Instant::now();
        let mut state = QuotaState::default();
        reading(&mut state, now);
        state.on(QuotaEvent::Activity, now, WAIT);
        state.on(
            QuotaEvent::ReadFinished(Err(QuotaError::RanModelTurn)),
            now,
            WAIT,
        );
        assert_eq!(state.phase, Phase::Stopped);
        let later = now + WAIT * 10;
        for event in [
            QuotaEvent::Requested,
            QuotaEvent::Activity,
            QuotaEvent::Deadline,
        ] {
            assert_eq!(state.on(event, later, WAIT), None);
        }
        assert_eq!(state.deadline(), None);
        assert_eq!(
            serde_json::to_value(state.snapshot()).unwrap(),
            json!({"windows": null, "error": "agy ran a model turn for an account command; quota reads stopped",
                "revision": 1})
        );
    }

    #[test]
    fn usage_keeps_only_gemini_windows_in_the_app_format() {
        let windows =
            serde_json::to_value(parse_usage(&usage(|_| {}), Some(0), 1_796_052_600.0).unwrap())
                .unwrap();
        assert_eq!(
            windows,
            json!([
                {"id": "gemini-weekly", "label": "Weekly", "durationMinutes": 10080,
                    "usedPercent": (1.0 - 0.9828372001647949) * 100.0, "resetsAt": 1_796_594_119.0,
                    "model": null, "observedAt": 1_796_052_600.0},
                {"id": "gemini-5h", "label": "5-hour", "durationMinutes": 300, "usedPercent": 0.0,
                    "resetsAt": null, "model": null, "observedAt": 1_796_052_600.0},
            ])
        );
    }

    #[test]
    fn quota_without_a_five_hour_reset_keeps_both_windows() {
        let output = usage(|output| {
            let buckets = output["command"]["data"]["groups"][0]["buckets"]
                .as_array_mut()
                .unwrap();
            buckets[0]["remaining_fraction"] = json!(0);
            buckets[1]["remaining_fraction"] = json!(0.95);
            buckets[1].as_object_mut().unwrap().remove("reset_time");
        });
        let windows = parse_usage(&output, Some(0), 1.0).unwrap();
        assert_eq!(windows.len(), 2);
        assert_eq!(windows[0].used_percent, 100.0);
        assert_eq!(windows[0].resets_at, Some(1_796_594_119.0));
        assert!((windows[1].used_percent - 5.0).abs() < 1e-10);
        assert_eq!(windows[1].resets_at, None);
    }

    #[test]
    fn unknown_windows_are_skipped_and_missing_gemini_buckets_fail() {
        let skipped = parse_usage(
            &usage(|output| {
                output["command"]["data"]["groups"][0]["buckets"][1]["window"] = json!("daily");
            }),
            Some(0),
            1.0,
        )
        .unwrap();
        assert_eq!(skipped.len(), 1);
        let missing = usage(|output| {
            output["command"]["data"]["groups"]
                .as_array_mut()
                .unwrap()
                .remove(0);
        });
        assert_eq!(
            parse_usage(&missing, Some(0), 1.0).unwrap_err(),
            QuotaError::Unexpected("missing gemini buckets")
        );
        assert_eq!(
            parse_usage(b"Signed out", Some(0), 1.0).unwrap_err(),
            QuotaError::Unexpected("not JSON")
        );
    }

    #[test]
    fn an_error_envelope_fails_one_read_without_stopping_reads() {
        let envelope = br#"{"status":"ERROR","error":{"message":"quota service unavailable"}}"#;
        assert_eq!(
            parse_usage(envelope, Some(1), 1.0).unwrap_err(),
            QuotaError::Exit(Some(1))
        );
        assert_eq!(
            parse_usage(envelope, Some(0), 1.0).unwrap_err(),
            QuotaError::Unexpected("status is not SUCCESS")
        );
        assert_eq!(
            parse_usage(b"Signed out", Some(1), 1.0).unwrap_err(),
            QuotaError::Exit(Some(1))
        );
        assert_eq!(
            parse_usage(br#"{"status":"ERROR","num_turns":1}"#, Some(1), 1.0).unwrap_err(),
            QuotaError::RanModelTurn
        );
    }

    #[test]
    fn usage_that_cannot_prove_it_ran_no_model_turn_trips_the_guard() {
        let changes: [fn(&mut Value); 4] = [
            |output| output["num_turns"] = json!(1),
            |output| output["usage"]["total_tokens"] = json!(12),
            |output| output["command"]["name"] = json!("prompt"),
            |output| {
                output.as_object_mut().unwrap().remove("num_turns");
            },
        ];
        for change in changes {
            assert_eq!(
                parse_usage(&usage(change), Some(0), 1.0).unwrap_err(),
                QuotaError::RanModelTurn
            );
        }
        assert_eq!(
            parse_usage(
                &usage(|output| output["status"] = json!("ERROR")),
                Some(0),
                1.0
            )
            .unwrap_err(),
            QuotaError::Unexpected("status is not SUCCESS")
        );
    }
}
