use super::desktop::{read_bundled_codex_version, record_bundled_codex_version};
use crate::observability::desktop::DesktopJournal;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

const VERSION: &str = "0.155.0-alpha.16";

fn bundled_path(application: &Path) -> PathBuf {
    let executable = application.join("Contents/Resources/codex-cli/bin/codex");
    std::fs::create_dir_all(executable.parent().expect("bundle directory")).expect("bundle layout");
    executable
}

fn bundled_executable(application: &Path, body: &str) -> PathBuf {
    let executable = bundled_path(application);
    std::fs::write(&executable, format!("#!/bin/sh\n{body}\n")).expect("bundled executable");
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755))
        .expect("executable permission");
    executable
}

#[test]
fn the_official_bundle_must_carry_the_selected_runtime_version() {
    let directory = tempfile::tempdir().expect("isolated official bundle");
    bundled_executable(directory.path(), &format!("echo 'codex-cli {VERSION}'"));
    let journal = DesktopJournal::in_dir(directory.path(), "launch", "install");
    record_bundled_codex_version(
        &journal,
        VERSION,
        read_bundled_codex_version(directory.path()),
    )
    .expect("matched bundle");
    assert!(
        journal
            .records()
            .iter()
            .any(|record| record["event"] == "desktop/version"
                && record["ok"] == true
                && record["bundledCodexVersion"] == VERSION)
    );
    let other = "0.158.0-alpha.2.1";
    record_bundled_codex_version(
        &journal,
        other,
        read_bundled_codex_version(directory.path()),
    )
    .expect_err("different runtime remains closed");
    let records = journal.records();
    let decision = records
        .iter()
        .find(|record| record["event"] == "desktop/decision")
        .expect("pairing decision");
    assert_eq!(decision["reason"], "incompatible-version");
    assert_eq!(decision["action"], "abort");
    assert_eq!(decision["requiredCodexVersion"], other);
}

#[test]
fn missing_and_broken_bundle_probes_are_observation_failures() {
    let version = format!("echo 'codex-cli {VERSION}'");
    for case in ["missing", "dangling", "unreadable", "failed", "malformed"] {
        let directory = tempfile::tempdir().expect("isolated official bundle");
        match case {
            "missing" => {}
            "dangling" => {
                std::os::unix::fs::symlink("missing", bundled_path(directory.path()))
                    .expect("broken executable");
            }
            "unreadable" => {
                let executable = bundled_executable(directory.path(), &version);
                std::fs::set_permissions(executable, std::fs::Permissions::from_mode(0o000))
                    .expect("unreadable executable");
            }
            "failed" => {
                bundled_executable(directory.path(), &format!("{version}; exit 1"));
            }
            "malformed" => {
                bundled_executable(directory.path(), &format!("echo 'not-codex {VERSION}'"));
            }
            _ => unreachable!(),
        }
        let journal = DesktopJournal::in_dir(directory.path(), "launch", "install");
        record_bundled_codex_version(
            &journal,
            VERSION,
            read_bundled_codex_version(directory.path()),
        )
        .expect_err(case);
        let records = journal.records();
        let decision = records
            .iter()
            .find(|record| record["event"] == "desktop/decision")
            .expect("observation decision");
        assert_eq!(decision["reason"], "observation-failed", "{case}");
        assert_eq!(decision["action"], "abort", "{case}");
    }
}
