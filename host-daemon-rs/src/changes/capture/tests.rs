use super::*;
use std::fs;
use std::process::Command;

fn run(root: &Path, args: &[&str]) {
    let status = Command::new("git")
        .arg("-C")
        .arg(root)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env_remove("GIT_CONFIG_COUNT")
        .args([
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=test@example.invalid",
        ])
        .args(args)
        .status()
        .unwrap();
    assert!(status.success());
}

fn repository(root: &Path) {
    fs::create_dir_all(root).unwrap();
    run(root, &["init", "-q"]);
    fs::write(root.join("a"), "before\n").unwrap();
    fs::write(root.join("b"), "before\n").unwrap();
    fs::write(root.join(".gitignore"), "out/\n").unwrap();
    run(root, &["add", "."]);
    run(root, &["commit", "-qm", "start"]);
}

#[tokio::test]
async fn survives_worktree_removal_and_amend_without_importing_previous_changes() {
    let lab = tempfile::tempdir().unwrap();
    let dir = lab.path().canonicalize().unwrap();
    let root = dir.join("repo");
    let work = dir.join("work");
    repository(&root);
    run(
        &root,
        &["worktree", "add", "--detach", "-q", work.to_str().unwrap()],
    );
    fs::write(work.join("a"), "after\n").unwrap();
    run(&work, &["commit", "-qam", "one"]);
    let one = hook::read_revision(&work, false).await.unwrap();
    fs::write(work.join("b"), "second\n").unwrap();
    run(&work, &["commit", "-qa", "--amend", "--no-edit"]);
    let two = hook::read_revision(&work, false).await.unwrap();
    run(&root, &["worktree", "remove", work.to_str().unwrap()]);
    let mut active = Active {
        revisions: vec![(work.clone(), one), (work.clone(), two)],
        ..Active::default()
    };
    active.reconcile().await;
    assert!(!work.exists());
    assert_eq!(active.batch.changes.len(), 2);
    assert_eq!(active.batch.changes[1]["path"], json!(work.join("b")));
    let key = TurnKey::new("thread", "turn");
    let store = store::Store::new(Some(&dir));
    let edits = json!({"changes":active.batch.changes,"incomplete":false});
    store.save(key, edits.clone()).await.unwrap();
    let reload = store::Store::new(Some(&dir));
    assert!(reload.read("other", "turn").await.unwrap().is_none());
    assert_eq!(
        reload.read("thread", "turn").await.unwrap(),
        Some(edits.clone())
    );
    let mut page =
        json!({"data":[{"turnId":"turn","item":{"id":"a"}},{"turnId":"turn","item":{"id":"b"}}]});
    assert!(reload.project("thread", &mut page).await);
    assert_eq!(page["data"][0]["rcShellEdits"], edits);
    assert!(page["data"][1].get("rcShellEdits").is_none());
    reload.forget("thread".into()).await.unwrap();
    assert!(reload.read("thread", "turn").await.unwrap().is_none());
}

#[tokio::test]
async fn dirty_baseline_is_local_to_each_turn_and_native_edits_win() {
    let lab = tempfile::tempdir().unwrap();
    let root = lab.path().canonicalize().unwrap();
    repository(&root);
    fs::write(root.join("a"), "mine\n").unwrap();
    let base = Baseline::start(&root).await.unwrap().unwrap();
    fs::write(root.join("a"), "yours\n").unwrap();
    fs::write(root.join("b"), "covered\n").unwrap();
    let later = Baseline::start(&root).await.unwrap().unwrap();
    fs::create_dir(root.join("out")).unwrap();
    fs::write(root.join("out/result"), "ignored").unwrap();
    std::os::unix::fs::symlink(root.join("a"), root.join("link")).unwrap();
    fs::write(root.join("new"), "hello\n").unwrap();
    let mut batch = Batch::default();
    batch.covered.insert(root.join("b"));
    base.finish(&mut batch).await.unwrap();
    assert_eq!(batch.changes.len(), 2);
    assert_eq!(batch.changes[0]["diff"], "@@ -1 +1 @@\n-mine\n+yours\n");
    assert_eq!(batch.changes[0]["rcOrigin"], "observed");
    let mut second = Batch::default();
    later.finish(&mut second).await.unwrap();
    assert_eq!(second.changes, batch.changes[1..]);
    assert_eq!(second.changes[0]["kind"]["type"], "add");
}

#[test]
fn command_proof_has_to_match_the_active_thread_turn_and_call() {
    let capture = Capture::new(None);
    let key = TurnKey::new("thread", "t");
    let item = json!({"id":"tool","type":"commandExecution"});
    capture.start(key.clone(), None);
    capture.record(&key, &item, true);
    assert!(capture.accepts(&key, Some("tool")));
    assert!(!capture.accepts(&TurnKey::new("other", "t"), Some("tool")));
    assert!(!capture.accepts(&TurnKey::new("thread", "older"), Some("tool")));
    assert!(!capture.accepts(&key, Some("different")));
    capture.record(&key, &item, false);
    assert!(!capture.accepts(&key, Some("tool")));
    assert!(!capture.accepts(&key, None));
}
