use super::*;
use serde_json::json;

#[tokio::test]
async fn interrupted_append_is_ignored_by_reads_and_repaired_before_the_next_write() {
    let home = tempfile::TempDir::new().unwrap();
    let store = Store::new(home.path().to_path_buf());
    let mut first = frame(
        "thread",
        "turn",
        "item/started",
        json!({"id":"first","type":"commandExecution"}),
    );
    store.record(&mut first).await.unwrap();
    let file = path(home.path(), "thread");
    OpenOptions::new()
        .append(true)
        .open(&file)
        .unwrap()
        .write_all(b"{incomplete")
        .unwrap();
    assert_eq!(read(home.path(), "thread").unwrap().items.len(), 1);
    let replacement = Store::new(home.path().to_path_buf());
    let mut second = frame(
        "thread",
        "turn",
        "item/started",
        json!({"id":"second","type":"commandExecution"}),
    );
    replacement.record(&mut second).await.unwrap();
    let restored = read(home.path(), "thread").unwrap();
    assert_eq!(restored.items.len(), 2);
    assert_eq!(
        restored.items["second"].started_at_ordinal,
        restored.items["first"].started_at_ordinal + 1
    );
}

#[tokio::test]
async fn failed_persistence_does_not_advertise_an_uncommitted_position() {
    let home = tempfile::TempDir::new().unwrap();
    fs::write(home.path().join("remotecoder-history"), b"occupied").unwrap();
    let store = Store::new(home.path().to_path_buf());
    let mut note = frame(
        "thread",
        "turn",
        "item/started",
        json!({"id":"first","type":"commandExecution"}),
    );
    assert!(store.record(&mut note).await.is_err());
    assert!(note["params"].get("startedAtOrdinal").is_none());
}

fn frame(thread: &str, turn: &str, method: &str, item: Value) -> Value {
    json!({"method":method,"params":{"threadId":thread,"turnId":turn,"item":item,"startedAtMs":1000,"completedAtMs":2000}})
}

#[tokio::test]
async fn creation_record_survives_a_new_store_and_proves_only_its_own_thread() {
    use std::os::unix::fs::PermissionsExt;
    let home = tempfile::TempDir::new().unwrap();
    let thread = "claude_00000000-0000-4000-8000-000000000001";
    Store::new(home.path().to_path_buf())
        .record_minted(thread)
        .await
        .unwrap();

    let restarted = Store::new(home.path().to_path_buf());
    assert!(restarted.is_minted(thread).unwrap());
    assert!(
        !restarted
            .is_minted("claude_00000000-0000-4000-8000-000000000002")
            .unwrap()
    );
    assert!(restarted.record_minted(thread).await.is_err());
    let record = minted_path(home.path(), thread);
    assert_eq!(
        fs::metadata(&record).unwrap().permissions().mode() & 0o777,
        0o600
    );

    let copied = "claude_00000000-0000-4000-8000-000000000003";
    fs::copy(&record, minted_path(home.path(), copied)).unwrap();
    assert!(restarted.is_minted(copied).is_err());
    let truncated = "claude_00000000-0000-4000-8000-000000000004";
    fs::write(minted_path(home.path(), truncated), b"{\"threadId\":").unwrap();
    assert!(restarted.is_minted(truncated).is_err());
    let linked = "claude_00000000-0000-4000-8000-000000000005";
    let elsewhere = tempfile::TempDir::new().unwrap();
    Store::new(elsewhere.path().to_path_buf())
        .record_minted(linked)
        .await
        .unwrap();
    std::os::unix::fs::symlink(
        minted_path(elsewhere.path(), linked),
        minted_path(home.path(), linked),
    )
    .unwrap();
    assert!(restarted.is_minted(linked).is_err());
}

#[tokio::test]
async fn a_cancelled_caller_keeps_the_thread_locked_until_its_blocking_write_ends() {
    let home = tempfile::TempDir::new().unwrap();
    let store = Store::new(home.path().to_path_buf());
    let (started_sender, started) = std::sync::mpsc::channel();
    let (release, released) = std::sync::mpsc::channel::<()>();
    let held = store.thread("thread").await.lock_owned().await;
    let write = tokio::spawn(under_guards(held, move |_| {
        started_sender.send(()).unwrap();
        released.recv().unwrap();
    }));
    tokio::task::spawn_blocking(move || started.recv())
        .await
        .unwrap()
        .unwrap();

    write.abort();
    let _ = write.await;
    assert!(store.thread("thread").await.try_lock_owned().is_err());

    release.send(()).unwrap();
    store.thread("thread").await.lock_owned().await;
}

#[test]
fn historical_id_capacity_identity_records_refuse_keys_before_map_insertion() {
    let item = |id: String, turn_id: String, client_id: String| {
        Record::Item(ItemIdentity {
            id,
            turn_id,
            started_at_ordinal: 0,
            started_at_ms: 1,
            completed_at_ms: None,
            is_complete: false,
            client_id: Some(client_id),
            synthetic_item: None,
        })
    };
    let turn = Record::Turn(TurnIdentity {
        id: "x".repeat(4097),
        started_at_ms: 1,
        completed_at_ms: None,
        status: "inProgress".into(),
        error: None,
        recovery: None,
    });
    let encode = |record: &Record| format!("{}\n", json!(record)).into_bytes();
    let short = || "short".to_owned();
    let long = || "x".repeat(4097);
    let longest = format!("{}#{}", "m".repeat(4096), usize::MAX);
    let accepted = parse(&encode(&item(longest, short(), short()))).unwrap();
    assert_eq!(accepted.items.len(), 1);
    for (record, limit) in [
        (item("x".repeat(4129), short(), short()), 4128),
        (item(short(), long(), short()), 4096),
        (item(short(), short(), long()), 4096),
        (turn, 4096),
    ] {
        let error = parse(&encode(&record))
            .err()
            .expect("oversized identity must be refused");
        let capacity = error
            .downcast_ref::<crate::providers::claude::capacity::CapacityExceeded>()
            .unwrap();
        assert_eq!(capacity.resource, "historical identity ID bytes");
        assert_eq!(capacity.limit, limit);
    }
}

#[tokio::test]
async fn a_refused_input_keeps_the_fork_note_for_the_next_admitted_input() {
    let home = tempfile::tempdir().unwrap();
    let store = Store::new(home.path().to_owned());
    assert!(
        store
            .admit_input("claude_plain", None, std::io::Result::Ok)
            .await
            .unwrap()
            .unwrap()
            .is_none()
    );
    assert!(!home.path().join("remotecoder-history").exists());
    store
        .record_fork_note("claude_fork", "RemoteCoder note: fork facts.".to_owned())
        .await
        .unwrap();
    let rejected = store
        .admit_input("claude_fork", None, |_| {
            Err::<(), _>(std::io::Error::other("writer stopped"))
        })
        .await
        .unwrap();
    assert!(rejected.is_err());
    let admitted = store
        .admit_input("claude_fork", None, std::io::Result::Ok)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(admitted.as_deref(), Some("RemoteCoder note: fork facts."));
    let next = store
        .admit_input("claude_fork", None, std::io::Result::Ok)
        .await
        .unwrap()
        .unwrap();
    assert!(next.is_none());
}
