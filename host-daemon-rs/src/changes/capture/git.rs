use std::collections::{BTreeMap, HashSet};
use std::io::Read;
use std::path::{Path, PathBuf};

use crate::storage::no_follow::Root;
use anyhow::{Context, Result, ensure};
use serde_json::json;

use super::super::{BUDGETS, collect, git, repository_root, required_output, turn};
use super::{Batch, Revision, oid};

const DIRTY_BYTES: usize = 512 * 1024;
const MAX_DIRTY: usize = 512;

pub(super) struct Baseline {
    pub root: PathBuf,
    pub head: String,
    dirty: BTreeMap<String, Option<String>>,
}

impl Baseline {
    pub(super) async fn start(directory: &Path) -> Result<Option<Self>> {
        let Some(root) = repository_root(directory).await? else {
            return Ok(None);
        };
        let (head, status) = tokio::try_join!(head(&root), status(&root))?;
        let base = root.clone();
        let dirty = tokio::task::spawn_blocking(move || {
            let files = Root::open_existing(&base)?;
            let mut remaining = DIRTY_BYTES;
            let mut dirty = BTreeMap::new();
            for (relative, _) in status {
                let text = read(&files, &base.join(&relative), remaining)
                    .ok()
                    .flatten();
                remaining -= text.as_ref().map_or(0, String::len);
                dirty.insert(relative, text);
            }
            Ok::<_, anyhow::Error>(dirty)
        })
        .await??;
        Ok(Some(Self { root, head, dirty }))
    }

    pub(super) fn clean(root: PathBuf, head: String) -> Self {
        Self {
            root,
            head,
            dirty: BTreeMap::new(),
        }
    }

    pub(super) fn advance(&mut self, revision: &Revision, batch: &mut Batch) {
        if revision.before.as_ref() != Some(&self.head) {
            batch.incomplete = true;
            return;
        }
        self.head.clone_from(&revision.head);
        for change in &batch.changes {
            if let Some(relative) = change["path"]
                .as_str()
                .and_then(|path| Path::new(path).strip_prefix(&self.root).ok())
                .and_then(Path::to_str)
            {
                self.dirty.remove(relative);
            }
        }
    }

    pub(super) async fn finish(&self, batch: &mut Batch) -> Result<()> {
        let root = &self.root;
        let (now, paths) = tokio::try_join!(head(root), status(root))?;
        ensure!(now == self.head, "checkout head changed");
        let mut tracked = Vec::new();
        let mut local = HashSet::new();
        for (path, untracked) in paths {
            if batch.covered.contains(&root.join(&path)) {
                continue;
            }
            if untracked || self.dirty.contains_key(&path) {
                local.insert(path);
            } else {
                tracked.push(path);
            }
        }
        local.extend(self.dirty.keys().cloned());
        if !tracked.is_empty() {
            let mut args = vec![now.as_str(), "--"];
            args.extend(tracked.iter().map(String::as_str));
            diff(batch, root, root, &args, "observed").await?;
        }
        if local.is_empty() {
            return Ok(());
        }
        let mut order = local.into_iter().collect::<Vec<_>>();
        order.sort();
        order.retain(|p| !batch.covered.contains(&root.join(p)));
        let base = root.clone();
        let contents = tokio::task::spawn_blocking(move || {
            let files = Root::open_existing(&base)?;
            let mut remaining = BUDGETS.hunk_bytes;
            let mut contents = Vec::new();
            for path in order {
                let text = read(&files, &base.join(&path), remaining);
                if let Ok(Some(value)) = &text {
                    remaining -= value.len()
                }
                contents.push((path, text));
            }
            Ok::<_, anyhow::Error>(contents)
        })
        .await??;
        for (relative, contents) in contents {
            let Ok(after) = contents else {
                batch.incomplete = true;
                continue;
            };
            let before = match self.dirty.get(&relative) {
                Some(None) => {
                    batch.incomplete = true;
                    continue;
                }
                Some(Some(text)) => Some(text.as_str()),
                None => None,
            };
            if before == after.as_deref() {
                continue;
            }
            let (kind, body) = match (before, after.as_deref()) {
                (None, _) => ("add", after),
                (Some(old), None) => ("delete", Some(old.to_owned())),
                (Some(_), Some(_)) => (
                    "update",
                    turn::net_patch(&relative, before, after.as_deref())
                        .await
                        .and_then(|s| s.find("\n@@").map(|i| s[i + 1..].to_owned())),
                ),
            };
            batch.push(json!({"path":root.join(relative),"rcRoot":root,"rcOrigin":"observed","kind":{"type":kind},"diff":body}));
        }
        Ok(())
    }
}

fn read(root: &Root, path: &Path, remaining: usize) -> Result<Option<String>> {
    let Some(file) = root.open_file(path)? else {
        return Ok(None);
    };
    let limit = remaining.min(BUDGETS.file_patch_bytes);
    ensure!(file.metadata()?.len() <= limit as u64, "file too large");
    let mut text = String::new();
    file.take(limit as u64 + 1).read_to_string(&mut text)?;
    ensure!(
        text.len() <= limit && !text.contains('\0'),
        "unsupported content"
    );
    Ok(Some(text))
}

async fn head(root: &Path) -> Result<String> {
    let id = required_output(root, &["rev-parse", "--verify", "HEAD"]).await?;
    ensure!(oid(&id), "invalid HEAD");
    Ok(id)
}

async fn status(root: &Path) -> Result<Vec<(String, bool)>> {
    let output = collect(
        git(
            root,
            &[
                "status",
                "--porcelain=v1",
                "-z",
                "--no-renames",
                "--untracked-files=all",
                "--ignore-submodules=all",
            ],
        ),
        &[],
        128 * 1024,
    )
    .await?;
    ensure!(
        output.status.success() && output.complete,
        "unavailable checkout status"
    );
    let text = String::from_utf8(output.stdout)?;
    let mut paths = Vec::new();
    for line in text.split_terminator('\0') {
        ensure!(
            paths.len() < MAX_DIRTY && line.len() > 3,
            "invalid or large checkout status"
        );
        paths.push((line[3..].to_owned(), line.starts_with("??")));
    }
    Ok(paths)
}

impl Revision {
    pub(super) async fn capture(&self, root: &Path, batch: &mut Batch) -> Result<()> {
        let Some(old) = self.before.as_deref() else {
            return Ok(());
        };
        let parents =
            required_output(&self.common, &["rev-list", "--parents", "-1", &self.head]).await?;
        ensure!(parents.split_whitespace().count() <= 2, "merge commit");
        diff(
            batch,
            root,
            &self.common,
            &[old, &self.head, "--"],
            "commit",
        )
        .await
    }
}

async fn diff(
    batch: &mut Batch,
    root: &Path,
    directory: &Path,
    revisions: &[&str],
    origin: &str,
) -> Result<()> {
    let mut args = vec![
        "--literal-pathspecs",
        "diff",
        "--raw",
        "-z",
        "--patch",
        "--no-renames",
        "--no-color",
        "--no-ext-diff",
        "--no-textconv",
        "--no-relative",
        "--ignore-submodules=all",
        "--unified=3",
    ];
    args.extend_from_slice(revisions);
    let output = collect(git(directory, &args), &[], BUDGETS.hunk_bytes + 512 * 1024).await?;
    ensure!(
        output.status.success() && output.complete,
        "missing or oversized diff"
    );
    if output.stdout.is_empty() {
        return Ok(());
    }
    let text = String::from_utf8(output.stdout)?;
    let (meta, patch) = text.split_once("\0\0").context("missing raw diff")?;
    let fields = meta.split('\0').collect::<Vec<_>>();
    let mut patches = patch.split("\ndiff --git ");
    ensure!(fields.len() % 2 == 0, "invalid raw diff");
    for pair in fields.chunks_exact(2) {
        let section = patches.next().context("missing patch")?;
        let relative = pair[1];
        let path = root.join(relative);
        if batch.covered.contains(&path) {
            continue;
        }
        let mut body = section.find("\n@@").map(|i| section[i + 1..].to_owned());
        if let Some(text) = &mut body
            && !text.ends_with('\n')
        {
            text.push('\n');
        }
        let kind = match pair[0].as_bytes().last() {
            Some(b'A') => "add",
            Some(b'D') => "delete",
            Some(b'M') => "update",
            _ => {
                batch.incomplete = true;
                continue;
            }
        };
        if kind != "update" {
            body = body.map(|hunks| {
                let mut content = String::new();
                for line in hunks.split_inclusive('\n').skip(1) {
                    if line.starts_with('\\') {
                        content.pop();
                    } else if let Some(value) = line.strip_prefix(['+', '-']) {
                        content.push_str(value)
                    }
                }
                content
            });
        }
        batch.push(
            json!({"path":path,"rcRoot":root,"rcOrigin":origin,"kind":{"type":kind},"diff":body}),
        );
    }
    ensure!(patches.next().is_none(), "extra patch");
    Ok(())
}
