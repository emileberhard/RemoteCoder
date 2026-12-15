use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};

use super::Revision;
use crate::agents::jobs::context::ProvenCaller;
use crate::gateway::Gateway;
use crate::turns::TurnKey;

pub(crate) const ARGUMENT: &str = "capture-git-change";

pub(crate) fn configuration() -> Option<Vec<(String, String)>> {
    if std::env::var_os("GIT_CONFIG_COUNT").is_some() {
        return None;
    }
    let binary = std::env::current_exe().ok()?;
    let quoted = binary.to_str()?.replace('\'', "'\\''");
    let command = format!("'{quoted}' {ARGUMENT} \"$@\" >/dev/null 2>&1 || :");
    let mut vars = vec![("GIT_CONFIG_COUNT".into(), "3".into())];
    for (index, (key, value)) in [
        ("event", "post-commit"),
        ("event", "post-checkout"),
        ("command", command.as_str()),
    ]
    .into_iter()
    .enumerate()
    {
        vars.push((
            format!("GIT_CONFIG_KEY_{index}"),
            format!("hook.remoteCoderCapture.{key}"),
        ));
        vars.push((format!("GIT_CONFIG_VALUE_{index}"), value.to_owned()));
    }
    Some(vars)
}

pub(crate) fn configure_thread(method: &str, params: &mut Value) -> bool {
    if !matches!(method, "thread/start" | "thread/resume" | "thread/fork") || !params.is_object() {
        return false;
    }
    let Some(configuration) = configuration() else {
        return false;
    };
    for parent in [
        "/config",
        "/config/shell_environment_policy",
        "/config/shell_environment_policy/set",
    ] {
        if params
            .pointer(parent)
            .is_some_and(|p| !p.is_null() && !p.is_object())
        {
            return false;
        }
    }
    let fields = &mut params["config"]["shell_environment_policy"]["set"];
    if fields.get("GIT_CONFIG_COUNT").is_some() {
        return false;
    }
    for (key, value) in configuration {
        fields[key] = json!(value);
    }
    true
}

pub(crate) fn invoke() {
    let mut args = std::env::args_os().skip(2);
    let checkout = match args.next() {
        None => false,
        Some(old) if old.as_encoded_bytes().iter().all(|b| *b == b'0') => true,
        _ => return,
    };
    let Ok(directory) = std::env::current_dir() else {
        return;
    };
    let Ok(rt) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return;
    };
    rt.block_on(async {
        let _ = tokio::time::timeout(
            Duration::from_millis(300),
            crate::agents::client::report_git(directory, checkout),
        )
        .await;
    });
}

impl Gateway {
    pub(crate) async fn observe_git(
        &self,
        owner: ProvenCaller,
        directory: PathBuf,
        checkout: bool,
    ) -> Result<()> {
        let turn = owner.turn_id.context("missing active turn")?;
        let key = TurnKey::new(owner.conversation.thread_id, turn);
        if !self
            .shell_edits
            .accepts(&key, owner.tool_call_id.as_deref())
        {
            return Ok(());
        }
        ensure!(
            directory.is_absolute() && directory.join(".git").try_exists()?,
            "invalid checkout"
        );
        let revision = revision(&directory, checkout).await?;
        if let Some(revision) = revision {
            self.shell_edits.revision(&key, directory, revision);
        }
        Ok(())
    }
}

async fn revision(root: &Path, checkout: bool) -> Result<Option<Revision>> {
    let revision = read_revision(root, checkout).await?;
    if revision.common.starts_with(std::env::temp_dir())
        || ["/tmp", "/private/tmp", "/var/tmp", "/private/var/folders"]
            .iter()
            .any(|base| revision.common.starts_with(base))
    {
        return Ok(None);
    }
    Ok(Some(revision))
}

pub(super) async fn read_revision(root: &Path, checkout: bool) -> Result<Revision> {
    let mut args = vec![
        "rev-parse",
        "--path-format=absolute",
        "--git-common-dir",
        "HEAD",
    ];
    if !checkout {
        args.push("HEAD@{1}");
    }
    let text = super::super::required_output(root, &args).await?;
    let mut lines = text.lines();
    let common = PathBuf::from(lines.next().context("missing Git directory")?);
    let head = lines.next().context("missing HEAD")?.to_owned();
    let before = lines.next().map(str::to_owned);
    ensure!(
        lines.next().is_none()
            && common.is_absolute()
            && super::oid(&head)
            && (checkout || before.as_deref().is_some_and(super::oid)),
        "invalid revision"
    );
    Ok(Revision {
        common,
        head,
        before,
    })
}
