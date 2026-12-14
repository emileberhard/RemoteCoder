use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OpenFlags};
use std::path::{Path, PathBuf};

use crate::providers::codex::daemon::CodexAppServer;
use crate::runtime::recovery::RuntimeSwap;

pub(super) fn guard(app_server: &CodexAppServer, swap: &RuntimeSwap) -> Result<()> {
    if let (Some(source), Some(target)) = (&swap.source_identity, &swap.target_identity)
        && source.codex_sha256 == target.codex_sha256
    {
        return Ok(());
    }

    let native_home = app_server.provider_home()?;
    let sqlite_home = app_server
        .child_environment()
        .get("CODEX_SQLITE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("CODEX_SQLITE_HOME").map(PathBuf::from));
    require_empty_dictations(&native_home.join("queue_1.sqlite"))?;
    if let Some(home) = sqlite_home.filter(|home| home != native_home) {
        require_empty_dictations(&home.join("queue_1.sqlite"))?;
    }
    Ok(())
}

fn require_empty_dictations(path: &Path) -> Result<()> {
    match path.try_exists() {
        Ok(false) => return Ok(()),
        Ok(true) => {}
        Err(_) => anyhow::bail!("Cannot verify queued dictations before Codex rollback"),
    }
    let queue = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .context("Cannot open the native queue before Codex rollback")?;
    let initialized: bool = queue.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'queued_items')",
        [],
        |row| row.get(0),
    ).context("Cannot verify the native queue schema before Codex rollback")?;
    if !initialized {
        return Ok(());
    }
    let any: bool = queue
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM queued_items
         WHERE json_type(payload_json, '$.DictatedUserInput') IS NOT NULL)",
            [],
            |row| row.get(0),
        )
        .context("Cannot verify queued dictations before Codex rollback")?;
    ensure!(
        !any,
        "Codex rollback is blocked while native dictations remain queued. Send or remove them before restoring a different runtime."
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dictation_rollback_blocks_only_a_queue_with_the_new_payload() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("queue_1.sqlite");
        require_empty_dictations(&path).unwrap();
        let queue = Connection::open(&path).unwrap();
        queue
            .execute_batch("CREATE TABLE queued_items (payload_json TEXT NOT NULL);")
            .unwrap();
        for input in [
            r#"{"UserInput":{"text":"mentions DictatedUserInput"}}"#,
            r#"{"DictatedUserInput":{"content":[]}}"#,
        ] {
            let dictated = input.starts_with(r#"{"DictatedUserInput""#);
            queue
                .execute("INSERT INTO queued_items VALUES (?)", [input])
                .unwrap();
            assert_eq!(require_empty_dictations(&path).is_err(), dictated);
        }
        queue.execute("DELETE FROM queued_items", []).unwrap();
        require_empty_dictations(&path).unwrap();
    }
}
