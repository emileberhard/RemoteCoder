use super::codex::codex_writers;
use super::transcript::tail_boundary;
use super::*;
use crate::time::parse_rfc3339_seconds;
use serde_json::{Value, json};
use std::io::Write;
use std::path::Path;

fn claude_boundary(records: &[Value], owner: u64) -> Option<ActivityState> {
    records
        .iter()
        .filter_map(|value| claude::boundary(value.to_string().as_bytes()).unwrap())
        .next_back()
        .and_then(|boundary| boundary.state_since(owner as i64))
}

fn codex_boundary(records: &[Value], owner: i64) -> ActivityState {
    records
        .iter()
        .filter_map(|value| codex::boundary(value.to_string().as_bytes()).unwrap())
        .next_back()
        .and_then(|boundary| boundary.state_since(owner))
        .unwrap_or(ActivityState::Unknown)
}

fn claude(kind: &str, reason: Option<&str>) -> Value {
    json!({"type": kind, "timestamp": "2026-09-05T12:00:00Z", "message": {"content": "text", "stop_reason": reason}})
}

#[test]
fn the_newest_real_boundary_decides_a_claude_turns_state() {
    let working = || claude("assistant", Some("tool_use"));
    let finished = || claude("assistant", Some("end_turn"));
    let with = |mut record: Value, key: &str, value: Value| {
        record[key] = value;
        record
    };
    let user = |content: Value| with(claude("user", None), "message", json!({"content":content}));
    let resumed = parse_rfc3339_seconds("2026-09-05T12:00:01Z").unwrap() as u64;
    for (records, owner_started, expected) in [
        (
            vec![
                working(),
                finished(),
                json!({"type":"ai-title","aiTitle":"renamed"}),
            ],
            0,
            Some(ActivityState::Idle),
        ),
        (
            vec![working(), claude("user", None)],
            0,
            Some(ActivityState::Working),
        ),
        (vec![working()], resumed, None),
        (vec![finished()], resumed, Some(ActivityState::Idle)),
        (
            vec![
                finished(),
                with(working(), "isSidechain", json!(true)),
                with(claude("user", None), "isMeta", json!(true)),
                user(json!("<system-reminder>context</system-reminder>")),
            ],
            0,
            Some(ActivityState::Idle),
        ),
        (
            vec![
                working(),
                user(json!([{"type":"text","text":"[Request interrupted by user]"}])),
            ],
            0,
            Some(ActivityState::Idle),
        ),
        (
            vec![with(
                claude("system", None),
                "subtype",
                json!("turn_duration"),
            )],
            0,
            Some(ActivityState::Idle),
        ),
        (
            vec![
                finished(),
                with(claude("user", None), "timestamp", json!("invalid")),
            ],
            0,
            Some(ActivityState::Unknown),
        ),
    ] {
        assert_eq!(
            claude_boundary(&records, owner_started),
            expected,
            "{records:?}"
        );
    }
}

#[test]
fn torn_or_invalid_transcripts_are_unavailable() {
    let file = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(file.path(), b"{\"type\":\"user\"}\n{\"type\":").unwrap();
    assert!(tail_boundary(file.path(), claude::boundary).is_err());
    std::fs::write(file.path(), b"broken\n").unwrap();
    assert!(tail_boundary(file.path(), claude::boundary).is_err());
}

#[test]
fn codex_requires_a_current_owner_and_explicit_boundary() {
    let start = json!({"type":"event_msg","timestamp":"2026-09-05T12:00:00Z","payload":{"type":"task_started"}});
    assert_eq!(
        codex_boundary(std::slice::from_ref(&start), 0),
        ActivityState::Working
    );
    let resumed = parse_rfc3339_seconds("2026-09-05T12:00:01Z").unwrap();
    assert_eq!(
        codex_boundary(std::slice::from_ref(&start), resumed),
        ActivityState::Unknown
    );
    for end in ["task_complete", "turn_aborted"] {
        let stop =
            json!({"type":"event_msg","timestamp":"2026-09-05T12:00:02Z","payload":{"type":end}});
        assert_eq!(
            codex_boundary(&[start.clone(), stop], 0),
            ActivityState::Idle
        );
    }
}

#[test]
fn only_external_writable_codex_rollouts_establish_ownership() {
    let inventory = "p10\nccodex\nf5\naw\ntREG\nn/home/.codex/sessions/managed.jsonl\np20\nccodex\nf6\nar\ntREG\nn/home/.codex/sessions/read.jsonl\nf7\naw\ntREG\nn/home/.codex/sessions/owned.jsonl\nf8\naw\ntREG\nn/elsewhere/foreign.jsonl\np30\nccodex-code-mode\nf9\naw\ntREG\nn/home/.codex/sessions/tool.jsonl\n";
    let files = codex_writers(inventory, Path::new("/home/.codex"), 10);
    assert_eq!(files.len(), 1);
    assert_eq!(
        files[&20],
        vec![PathBuf::from("/home/.codex/sessions/owned.jsonl")]
    );
}

#[test]
fn transcript_cache_rechecks_rewrites_and_drops_dead_owners() {
    let file = tempfile::NamedTempFile::new().unwrap();
    let mut cache = TranscriptCache::default();
    let write = |reason| {
        std::fs::write(
            file.path(),
            format!("{}\n", claude("assistant", Some(reason))),
        )
        .unwrap();
        std::fs::File::open(file.path())
            .unwrap()
            .set_modified(
                std::time::UNIX_EPOCH
                    + std::time::Duration::from_secs(if reason == "end_turn" { 1 } else { 2 }),
            )
            .unwrap();
    };
    let classify = claude::boundary;
    let state = |boundary: Option<transcript::Boundary>, owner| {
        boundary.and_then(|boundary| boundary.state_since(owner))
    };
    write("end_turn");
    assert_eq!(
        state(cache.boundary(file.path(), classify).unwrap(), 0),
        Some(ActivityState::Idle)
    );
    assert_eq!(
        state(
            cache
                .boundary(file.path(), |_| panic!("unchanged file must stay cached"))
                .unwrap(),
            0
        ),
        Some(ActivityState::Idle)
    );
    write("tool_use");
    let boundary = cache.boundary(file.path(), classify).unwrap();
    assert_eq!(state(boundary, 0), Some(ActivityState::Working));
    let asked = parse_rfc3339_seconds("2026-09-05T12:00:00Z").unwrap();
    assert_eq!(
        boundary.and_then(|boundary| boundary.timestamp),
        Some(asked)
    );
    assert_eq!(state(boundary, asked + 1), None);
    cache.seen.clear();
    cache.finish();
    let recomputed = std::cell::Cell::new(false);
    cache
        .boundary(file.path(), |bytes| {
            recomputed.set(true);
            classify(bytes)
        })
        .unwrap();
    assert!(recomputed.get());
}

#[test]
fn bounded_codex_tail_reports_uncertainty_until_a_boundary_is_visible() {
    let mut file = tempfile::NamedTempFile::new().unwrap();
    let start = json!({"type":"event_msg","timestamp":"2026-09-05T12:00:00Z","payload":{"type":"task_started"}});
    let output = "x".repeat(8 << 20);
    let large = format!(
        r#"{{"type":"response_item","payload":{{"type":"function_call_output","output":"{output}"}}}}"#
    );
    writeln!(file, "{start}\n{large}").unwrap();
    assert!(
        tail_boundary(file.path(), codex::boundary)
            .unwrap()
            .is_none()
    );
    let complete = json!({"type":"event_msg","timestamp":"2026-09-05T13:00:00Z","payload":{"type":"task_complete"}});
    writeln!(file, "{complete}").unwrap();
    assert_eq!(
        tail_boundary(file.path(), codex::boundary)
            .unwrap()
            .unwrap()
            .state_since(0),
        Some(ActivityState::Idle)
    );
}

fn shell(script: &str) -> Command {
    let mut command = Command::new("/bin/sh");
    command.args(["-c", script]);
    command
}

#[tokio::test]
async fn command_output_and_diagnostics_are_bounded() {
    assert_eq!(output(shell("printf ready")).await.unwrap(), b"ready");
    let script = format!("head -c {} /dev/zero", MAXIMUM_STDOUT_BYTES + 1);
    let error = output(shell(&script)).await.unwrap_err();
    assert!(error.to_string().contains("inventory exceeds size limit"));
    let script = format!("head -c {} /dev/zero >&2", MAXIMUM_STDERR_BYTES + 1);
    let error = output(shell(&script)).await.unwrap_err();
    assert!(error.to_string().contains("diagnostics exceeds size limit"));
    let error = output(shell("echo skipped >&2")).await.unwrap_err();
    assert!(error.to_string().contains("incomplete coverage"));
}

#[tokio::test(start_paused = true)]
async fn a_hung_command_times_out() {
    let error = output(shell("sleep 300")).await.unwrap_err();
    assert!(error.to_string().contains("timed out"));
}

#[tokio::test]
async fn a_failed_command_takes_its_descendants_with_it() {
    let dir = tempfile::tempdir().unwrap();
    let pid_file = dir.path().join("lookup.pid");
    let script = format!(
        "sleep 300 & echo $! > '{}'; head -c {} /dev/zero >&2; wait",
        pid_file.display(),
        MAXIMUM_STDERR_BYTES + 1
    );
    let error = output(shell(&script)).await.unwrap_err();
    assert!(error.to_string().contains("diagnostics exceeds size limit"));
    let lookup = nix::unistd::Pid::from_raw(
        std::fs::read_to_string(&pid_file)
            .unwrap()
            .trim()
            .parse()
            .unwrap(),
    );
    crate::test_support::wait_until("the orphaned lookup to exit", move || {
        nix::sys::signal::kill(lookup, None).is_err()
    })
    .await;
}

#[test]
fn only_a_live_process_outside_the_gateway_owns_a_session_elsewhere() {
    let session = |thread_id: &str, pid: Option<i32>| SessionActivity {
        thread_id: thread_id.into(),
        state: ActivityState::Idle,
        owner: pid.map(|pid| SessionOwner::Client { pid }),
        waiting_since: None,
    };
    let mut exited = std::process::Command::new("true").spawn().unwrap();
    let exited_pid = exited.id() as i32;
    exited.wait().unwrap();
    let live_pid = std::process::id() as i32;
    let gateway_pid = 41;
    let claude = "claude_11111111-2222-4333-8444-555555555555";
    let mut snapshot = Snapshot {
        sessions: vec![
            session(claude, Some(gateway_pid)),
            session(claude, Some(live_pid)),
            session(claude, Some(exited_pid)),
            session("0199-codex", Some(live_pid)),
            session("claude_background", None),
        ],
        claude_available: true,
        codex_available: false,
    };

    snapshot.attribute_owners(&HashSet::from([gateway_pid]));

    assert_eq!(snapshot.client_owners(claude).unwrap(), vec![live_pid]);
    assert_eq!(
        serde_json::to_value(&snapshot.sessions[0]).unwrap()["owner"],
        "gateway"
    );
    assert_eq!(
        serde_json::to_value(&snapshot.sessions[1]).unwrap()["owner"],
        "client"
    );
    assert!(
        snapshot.sessions[2].owner.is_none(),
        "a reaped gateway child listed by a cached snapshot owns nothing"
    );
    assert!(
        snapshot
            .client_owners("claude_background")
            .unwrap()
            .is_empty()
    );
    assert!(
        snapshot.client_owners("0199-codex").is_err(),
        "an unreadable inventory never proves a session is free"
    );
}
