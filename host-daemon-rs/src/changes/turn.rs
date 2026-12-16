use std::collections::{HashMap, HashSet};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use anyhow::Result;
use futures_util::StreamExt;
use serde::Serialize;
use serde_json::Value;
use tokio::process::Command;

use super::checkouts::Roots;
use super::patch::{Budgets, ChangedFile, PatchSplitter};
use super::{Admission, BUDGETS, collect};

const MAXIMUM_RECONSTRUCTED_BYTES: u64 = 8 * 1024 * 1024;
const MAXIMUM_NET_DIFF_BYTES: usize = 32 * 1024 * 1024;
const CONCURRENT_NET_DIFFS: usize = 4;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Edit {
    pub path: String,
    pub change: Option<Change>,
}

impl Edit {
    pub(crate) fn recorded_bytes(&self) -> usize {
        self.path.len() + self.change.as_ref().map_or(0, Change::recorded_bytes)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Change {
    Add(String),
    Delete(String),
    Update {
        hunks: String,
        moved_to: Option<String>,
    },
}

impl Change {
    fn recorded_bytes(&self) -> usize {
        match self {
            Self::Add(content) | Self::Delete(content) => content.len(),
            Self::Update { hunks, moved_to } => {
                hunks.len() + moved_to.as_ref().map_or(0, String::len)
            }
        }
    }
}

#[derive(Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct TurnFile {
    pub root: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    origin: Option<String>,
    #[serde(flatten)]
    pub file: ChangedFile,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct TurnFiles {
    pub files: Vec<TurnFile>,
    pub unlisted_files: u64,
}

pub(crate) fn recorded_edits(item: &Value) -> Vec<Edit> {
    if item["type"] != "fileChange" || item["status"] != "completed" {
        return Vec::new();
    }
    recorded_files(item)
        .filter(|file| file.path.starts_with('/'))
        .map(|file| Edit {
            path: file.path,
            change: (!file.missing).then_some(file.change),
        })
        .collect()
}

struct RecordedFile {
    index: usize,
    root: Option<String>,
    origin: Option<String>,
    path: String,
    change: Change,
    missing: bool,
}

fn recorded_files(item: &Value) -> impl Iterator<Item = RecordedFile> + '_ {
    item["changes"]
        .as_array()
        .into_iter()
        .flatten()
        .enumerate()
        .filter_map(|(index, file)| {
            let path = file["path"].as_str().filter(|path| !path.is_empty())?;
            let diff = file["diff"].as_str();
            let kind = &file["kind"];
            let body = diff.unwrap_or_default();
            let change = match kind["type"].as_str()? {
                "add" => Change::Add(body.to_owned()),
                "delete" => Change::Delete(body.to_owned()),
                "update" => {
                    let moved_to = kind["movePath"]
                        .as_str()
                        .or_else(|| kind["move_path"].as_str());
                    let hunks = moved_to
                        .and_then(|target| body.strip_suffix(&format!("\n\nMoved to: {target}")))
                        .unwrap_or(body);
                    Change::Update {
                        hunks: hunks.to_owned(),
                        moved_to: moved_to.map(str::to_owned),
                    }
                }
                _ => return None,
            };
            Some(RecordedFile {
                index,
                root: file["rcRoot"].as_str().map(str::to_owned),
                origin: file["rcOrigin"].as_str().map(str::to_owned),
                path: path.to_owned(),
                change,
                missing: diff.is_none(),
            })
        })
}

#[derive(Default)]
pub(crate) struct ReplyEdits {
    items: Vec<(String, Vec<RecordedFile>)>,
    commands: usize,
    partial: bool,
    unlisted: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ReplyChanges {
    status: &'static str,
    reply_id: String,
    files: Vec<ReplyFile>,
    commands: usize,
    unlisted_files: u64,
    complete: bool,
    captured_at_ms: i64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ReplyFile {
    edit_id: String,
    original_path: String,
    #[serde(flatten)]
    file: TurnFile,
}

impl ReplyEdits {
    pub(crate) fn record(&mut self, item: &Value, budget: &AtomicUsize) -> bool {
        if item["type"] == "commandExecution" && item["status"] != "declined" {
            self.commands += 1;
        }
        if item["type"] != "fileChange" || item["status"] != "completed" {
            return true;
        }
        self.partial |= item["incomplete"] == true;
        let edits: Vec<_> = recorded_files(item).collect();
        let total = item["changes"].as_array().map_or(0, Vec::len);
        let Some(id) = item["id"].as_str().filter(|id| !id.is_empty()) else {
            self.unlisted += total as u64;
            return true;
        };
        let bytes = edits
            .iter()
            .map(|file| file.path.len() + file.change.recorded_bytes())
            .sum::<usize>()
            + id.len();
        if budget
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |left| {
                left.checked_sub(bytes)
            })
            .is_err()
        {
            return false;
        }
        self.unlisted += (total - edits.len()) as u64;
        self.items.push((id.to_owned(), edits));
        true
    }

    pub(crate) fn finish(self, reply_id: String, exhausted: bool) -> ReplyChanges {
        let mut roots = Roots::default();
        let mut budgets = BUDGETS;
        let mut files = Vec::new();
        let mut unlisted = self.unlisted;
        for (item_id, edits) in self.items.into_iter().rev() {
            for edit in edits {
                if budgets.files == 0 || budgets.response_bytes == 0 {
                    unlisted += 1;
                    continue;
                }
                let path = Path::new(&edit.path);
                let (root, relative) = if let Some(root) = edit.root.as_ref()
                    && let Ok(relative) = path.strip_prefix(root)
                {
                    (root.clone(), relative.to_string_lossy().into_owned())
                } else if path.is_absolute() {
                    locate(&mut roots, path)
                } else {
                    (".".to_owned(), edit.path.clone())
                };
                let patch = recorded_patch(&root, &relative, &edit.change);
                let edit_id = format!("{}:{item_id}", edit.index);
                let overhead = root.len() + edit.path.len() + edit_id.len();
                let mut splitter = PatchSplitter::new(Budgets {
                    response_bytes: budgets.response_bytes.saturating_sub(overhead),
                    files: 1,
                    ..budgets
                });
                splitter.push(patch.as_bytes());
                let mut split = splitter.finish();
                let Some(mut file) = split.files.pop().filter(|_| split.unlisted_files == 0) else {
                    unlisted += 1;
                    continue;
                };
                if edit.missing {
                    file.omitted = Some(super::patch::Omission {
                        reason: super::patch::OmissionReason::NotRecorded,
                        patch_bytes: 0,
                    });
                }
                budgets.files -= 1;
                budgets.response_bytes = budgets
                    .response_bytes
                    .saturating_sub(file.patch.len() + overhead);
                budgets.hunk_bytes = budgets.hunk_bytes.saturating_sub(file.patch.len());
                files.push(ReplyFile {
                    edit_id,
                    original_path: edit.path,
                    file: TurnFile {
                        root,
                        file,
                        origin: edit.origin,
                    },
                });
            }
        }
        ReplyChanges {
            status: "ready",
            reply_id,
            commands: self.commands,
            files,
            unlisted_files: unlisted,
            complete: exhausted && unlisted == 0 && !self.partial,
            captured_at_ms: crate::time::unix_millis(),
        }
    }
}

struct TouchedFile {
    path: String,
    relative: String,
    changes: Option<Vec<Change>>,
}

#[derive(Default)]
pub(crate) struct CommittedPaths(HashMap<String, (String, String)>);

impl CommittedPaths {
    pub(crate) fn include(
        &mut self,
        capture: &Value,
        edits: &mut Vec<Edit>,
        budget: &AtomicUsize,
    ) -> bool {
        let mut recorded = HashSet::new();
        for edit in edits.iter() {
            recorded.insert(edit.path.clone());
            if let Some(Change::Update {
                moved_to: Some(target),
                ..
            }) = &edit.change
            {
                recorded.insert(target.clone());
            }
        }
        for file in recorded_files(capture) {
            if file.origin.as_deref() != Some("commit") || recorded.contains(&file.path) {
                continue;
            }
            let Some(root) = file.root else { return false };
            let Ok(relative) = Path::new(&file.path).strip_prefix(&root) else {
                return false;
            };
            let relative = relative.to_string_lossy().into_owned();
            let edit = Edit {
                path: file.path,
                change: (!file.missing).then_some(file.change),
            };
            if budget
                .try_update(Ordering::Relaxed, Ordering::Relaxed, |left| {
                    left.checked_sub(edit.recorded_bytes())
                })
                .is_err()
            {
                return false;
            }
            self.0.insert(edit.path.clone(), (root, relative));
            edits.push(edit);
        }
        capture["incomplete"] != true
    }
}

pub(crate) async fn turn_files(
    edits: Vec<Edit>,
    commits: CommittedPaths,
    admission: &Admission,
) -> Result<TurnFiles> {
    let groups = admission.blocking(move || grouped(edits, commits)).await?;
    let mut turn = TurnFiles {
        files: Vec::new(),
        unlisted_files: 0,
    };
    let mut used_bytes = 0;
    for ((root, origin), files) in groups {
        let mut splitter = PatchSplitter::new(Budgets {
            file_patch_bytes: BUDGETS.file_patch_bytes,
            hunk_bytes: BUDGETS.hunk_bytes.saturating_sub(used_bytes),
            response_bytes: BUDGETS.response_bytes.saturating_sub(used_bytes),
            files: BUDGETS.files.saturating_sub(turn.files.len()),
        });
        let mut patched = futures_util::stream::iter(files)
            .map(|file| patches_of(&root, file))
            .buffered(CONCURRENT_NET_DIFFS);
        while let Some(patches) = patched.next().await {
            match patches {
                Some(patches) => {
                    for patch in patches {
                        splitter.push(patch.as_bytes());
                    }
                }
                None => turn.unlisted_files += 1,
            }
        }
        let split = splitter.finish();
        turn.unlisted_files += split.unlisted_files;
        for file in split.files {
            used_bytes += file.patch.len();
            turn.files.push(TurnFile {
                root: root.clone(),
                origin: origin.map(str::to_owned),
                file,
            });
        }
    }
    Ok(turn)
}

type FileGroups = indexmap::IndexMap<(String, Option<&'static str>), Vec<TouchedFile>>;

fn grouped(edits: Vec<Edit>, mut commits: CommittedPaths) -> FileGroups {
    let mut roots = Roots::default();
    let mut groups = FileGroups::new();
    let mut positions: HashMap<String, (usize, usize)> = HashMap::new();
    for Edit { path, change } in edits {
        if let Some(&(group, file)) = positions.get(&path) {
            let touched = &mut groups[group][file];
            match (&mut touched.changes, change) {
                (Some(changes), Some(change)) => changes.push(change),
                _ => touched.changes = None,
            }
            continue;
        }
        let (root, relative, origin) = match commits.0.remove(&path) {
            Some((root, relative)) => (root, relative, Some("commit")),
            None => {
                let (root, relative) = locate(&mut roots, Path::new(&path));
                (root, relative, None)
            }
        };
        let entry = groups.entry((root, origin));
        let group = entry.index();
        let files = entry.or_default();
        positions.insert(path.clone(), (group, files.len()));
        files.push(TouchedFile {
            path,
            relative,
            changes: change.map(|change| vec![change]),
        });
    }
    groups
}

fn locate(roots: &mut Roots, path: &Path) -> (String, String) {
    let name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default();
    let folder = path.parent().unwrap_or(Path::new("/"));
    let folder = std::fs::canonicalize(folder).unwrap_or_else(|_| folder.to_path_buf());
    if let Some(root) = roots.of(&folder)
        && let Ok(relative) = folder.join(&name).strip_prefix(&root)
    {
        return (
            root.to_string_lossy().into_owned(),
            relative.to_string_lossy().into_owned(),
        );
    }
    (folder.to_string_lossy().into_owned(), name)
}

async fn patches_of(root: &str, file: TouchedFile) -> Option<Vec<String>> {
    let changes = file.changes.as_deref()?;
    let recorded = || -> Vec<String> {
        changes
            .iter()
            .map(|change| recorded_patch(root, &file.relative, change))
            .collect()
    };
    let moved = changes.iter().any(|change| {
        matches!(
            change,
            Change::Update {
                moved_to: Some(_),
                ..
            }
        )
    });
    if changes.len() == 1 || moved {
        return Some(recorded());
    }
    let Some((before, after)) = reconstruct(Path::new(&file.path), changes).await else {
        return Some(recorded());
    };
    if before == after {
        return Some(Vec::new());
    }
    Some(
        match net_patch(&file.relative, before.as_deref(), after.as_deref()).await {
            Some(patch) => vec![patch],
            None => recorded(),
        },
    )
}

fn recorded_patch(root: &str, relative: &str, change: &Change) -> String {
    match change {
        Change::Add(content) => header(None, Some(relative)) + &whole(content, '+'),
        Change::Delete(content) => header(Some(relative), None) + &whole(content, '-'),
        Change::Update { hunks, moved_to } => {
            let target = moved_to.as_deref().map(|target| {
                Path::new(target).strip_prefix(root).map_or_else(
                    |_| target.to_owned(),
                    |inside| inside.to_string_lossy().into_owned(),
                )
            });
            let mut patch = header(Some(relative), Some(target.as_deref().unwrap_or(relative)));
            patch.push_str(hunks);
            if !hunks.is_empty() && !hunks.ends_with('\n') {
                patch.push('\n');
            }
            patch
        }
    }
}

fn header(old: Option<&str>, new: Option<&str>) -> String {
    let a = old.or(new).unwrap_or_default();
    let b = new.or(old).unwrap_or_default();
    let mut text = format!("diff --git {} {}\n", quoted("a/", a), quoted("b/", b));
    match (old, new) {
        (None, Some(_)) => text.push_str("new file mode 100644\n"),
        (Some(_), None) => text.push_str("deleted file mode 100644\n"),
        (Some(old), Some(new)) if old != new => {
            let _ = writeln!(text, "rename from {}", quoted("", old));
            let _ = writeln!(text, "rename to {}", quoted("", new));
        }
        _ => {}
    }
    let _ = writeln!(
        text,
        "--- {}",
        old.map_or("/dev/null".into(), |old| quoted("a/", old))
    );
    let _ = writeln!(
        text,
        "+++ {}",
        new.map_or("/dev/null".into(), |new| quoted("b/", new))
    );
    text
}

fn quoted(prefix: &str, path: &str) -> String {
    if !path
        .chars()
        .any(|character| character.is_ascii_control() || matches!(character, '"' | '\\'))
    {
        return format!("{prefix}{path}");
    }
    let mut text = String::from("\"");
    for character in prefix.chars().chain(path.chars()) {
        match character {
            '\x07' => text.push_str("\\a"),
            '\x08' => text.push_str("\\b"),
            '\t' => text.push_str("\\t"),
            '\n' => text.push_str("\\n"),
            '\x0b' => text.push_str("\\v"),
            '\x0c' => text.push_str("\\f"),
            '\r' => text.push_str("\\r"),
            '"' => text.push_str("\\\""),
            '\\' => text.push_str("\\\\"),
            character if character.is_ascii_control() => {
                let _ = write!(text, "\\{:03o}", character as u32);
            }
            character => text.push(character),
        }
    }
    text.push('"');
    text
}

fn whole(content: &str, sign: char) -> String {
    let lines: Vec<&str> = content.split_inclusive('\n').collect();
    if lines.is_empty() {
        return String::new();
    }
    let range = match lines.len() {
        1 => "1".to_string(),
        count => format!("1,{count}"),
    };
    let mut text = match sign {
        '+' => format!("@@ -0,0 +{range} @@\n"),
        _ => format!("@@ -{range} +0,0 @@\n"),
    };
    for line in lines {
        text.push(sign);
        text.push_str(line);
        if !line.ends_with('\n') {
            text.push_str("\n\\ No newline at end of file\n");
        }
    }
    text
}

async fn reconstruct(path: &Path, changes: &[Change]) -> Option<(Option<String>, Option<String>)> {
    let after = match tokio::fs::metadata(path).await {
        Ok(metadata) if metadata.is_file() && metadata.len() <= MAXIMUM_RECONSTRUCTED_BYTES => {
            Some(String::from_utf8(tokio::fs::read(path).await.ok()?).ok()?)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        _ => return None,
    };
    let mut state = after.clone();
    for change in changes.iter().rev() {
        state = match change {
            Change::Add(content) => {
                if state.as_deref() != Some(content.as_str()) {
                    return None;
                }
                None
            }
            Change::Delete(content) => {
                if state.is_some() {
                    return None;
                }
                Some(content.clone())
            }
            Change::Update { hunks, .. } => Some(reverse(state.as_deref()?, hunks)?),
        };
    }
    Some((state, after))
}

struct Hunk {
    old_count: usize,
    new_start: usize,
    new_count: usize,
    old: Vec<String>,
    new: Vec<String>,
}

fn hunks(diff: &str) -> Option<Vec<Hunk>> {
    let mut hunks: Vec<Hunk> = Vec::new();
    let mut previous = b' ';
    for line in diff.strip_suffix('\n').unwrap_or(diff).split('\n') {
        if let Some(rest) = line.strip_prefix("@@ -") {
            let (old_range, rest) = rest.split_once(" +")?;
            let (new_range, _) = rest.split_once(" @@")?;
            let (_, old_count) = range(old_range)?;
            let (new_start, new_count) = range(new_range)?;
            hunks.push(Hunk {
                old_count,
                new_start,
                new_count,
                old: Vec::new(),
                new: Vec::new(),
            });
            continue;
        }
        let hunk = hunks.last_mut()?;
        let kind = line.as_bytes().first().copied().unwrap_or(b' ');
        let text = line.get(1..).unwrap_or_default();
        match kind {
            b' ' => {
                hunk.old.push(format!("{text}\n"));
                hunk.new.push(format!("{text}\n"));
            }
            b'-' => hunk.old.push(format!("{text}\n")),
            b'+' => hunk.new.push(format!("{text}\n")),
            b'\\' => {
                if matches!(previous, b' ' | b'-') {
                    hunk.old.last_mut()?.pop();
                }
                if matches!(previous, b' ' | b'+') {
                    hunk.new.last_mut()?.pop();
                }
            }
            _ => return None,
        }
        previous = kind;
    }
    hunks
        .iter()
        .all(|hunk| hunk.old.len() == hunk.old_count && hunk.new.len() == hunk.new_count)
        .then_some(hunks)
}

fn range(text: &str) -> Option<(usize, usize)> {
    match text.split_once(',') {
        Some((start, count)) => Some((start.parse().ok()?, count.parse().ok()?)),
        None => Some((text.parse().ok()?, 1)),
    }
}

fn reverse(text: &str, diff: &str) -> Option<String> {
    let hunks = hunks(diff)?;
    let mut lines: Vec<&str> = text.split_inclusive('\n').collect();
    for hunk in hunks.iter().rev() {
        let start = match hunk.new_count {
            0 => hunk.new_start,
            _ => hunk.new_start.checked_sub(1)?,
        };
        let current = lines.get(start..start + hunk.new_count)?;
        if !current
            .iter()
            .copied()
            .eq(hunk.new.iter().map(String::as_str))
        {
            return None;
        }
        lines.splice(
            start..start + hunk.new_count,
            hunk.old.iter().map(String::as_str),
        );
    }
    Some(lines.concat())
}

pub(super) async fn net_patch(
    relative: &str,
    before: Option<&str>,
    after: Option<&str>,
) -> Option<String> {
    let directory = tempfile::tempdir().ok()?;
    let mut sides = Vec::with_capacity(2);
    for (name, content) in [("before", before), ("after", after)] {
        sides.push(match content {
            Some(content) => {
                let path = directory.path().join(name);
                tokio::fs::write(&path, content).await.ok()?;
                path
            }
            None => PathBuf::from("/dev/null"),
        });
    }
    let mut command = Command::new("git");
    command
        .current_dir(directory.path())
        .args([
            "diff",
            "--no-index",
            "--no-color",
            "--no-ext-diff",
            "--no-textconv",
            "--unified=3",
            "--",
        ])
        .args(&sides)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("LC_ALL", "C")
        .kill_on_drop(true);
    let output = collect(command, &[], MAXIMUM_NET_DIFF_BYTES).await.ok()?;
    if !output.complete || !matches!(output.status.code(), Some(0 | 1)) {
        return None;
    }
    let text = String::from_utf8(output.stdout).ok()?;
    let body = &text[text.find("\n@@")? + 1..];
    Some(header(before.map(|_| relative), after.map(|_| relative)) + body)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::changes::ChangeReader;
    use serde_json::json;

    #[tokio::test]
    async fn only_committed_paths_missing_from_the_turn_supplement_recorded_edits() {
        let mut edits = vec![Edit {
            path: "/gone/a".into(),
            change: Some(Change::Add("tool".into())),
        }];
        let change = |path, origin| {
            json!({"path":path, "rcRoot":"/gone", "rcOrigin":origin,
            "kind":{"type":"add"}, "diff":"shell"})
        };
        let capture = json!({"changes":[change("/gone/a","commit"),change("/gone/src/b","commit"),
            change("/gone/c","observed"),change("/gone/d","commitNet")]});
        let mut commits = CommittedPaths::default();
        assert!(commits.include(&capture, &mut edits, &AtomicUsize::new(2048)));
        let read = ChangeReader::default()
            .admit(|admission| async move { turn_files(edits, commits, &admission).await })
            .await
            .unwrap();
        assert_eq!(read.files.len(), 2);
        assert!(read.files[0].file.patch.contains("+tool"));
        assert_eq!(read.files[1].root, "/gone");
        assert_eq!(read.files[1].origin.as_deref(), Some("commit"));
        assert!(read.files[1].file.patch.contains("+++ b/src/b"));
    }

    #[test]
    fn replies_preserve_edits_in_order_even_if_other_diffs_are_missing() {
        let budget = AtomicUsize::new(2048);
        let mut reply = ReplyEdits::default();
        for (id, diff) in [
            ("later", Some("@@ -1 +1 @@\n-3\n+5\n")),
            ("lost", None),
            ("earlier", Some("@@ -1 +1 @@\n-1\n+3\n")),
        ] {
            assert!(reply.record(&json!({"id":id, "type":"fileChange", "status":"completed",
                "changes":[{"path":"/nonexistent-fixture/retry","kind":{"type":"update"},"diff":diff}]}), &budget));
        }
        let read = reply.finish("original".into(), true);
        assert_eq!(read.files.len(), 3);
        assert_eq!(read.files[0].edit_id, "0:earlier");
        assert!(read.files[0].file.file.patch.ends_with("-1\n+3\n"));
        assert_eq!(
            read.files[1].file.file.omitted.as_ref().unwrap().reason,
            super::super::patch::OmissionReason::NotRecorded
        );
        assert!(read.files[2].file.file.patch.ends_with("-3\n+5\n"));
    }

    #[test]
    fn unavailable_reply_patches_keep_path_kind_and_original_position() {
        let mut reply = ReplyEdits::default();
        assert!(reply.record(
            &json!({"id":"tool", "type":"fileChange", "status":"completed",
            "changes":[
                {"path":"unknown","kind":{"type":"other"}},
                {"path":"src/new","kind":{"type":"add"},"diff":null},
                {"path":"old","kind":{"type":"delete"},"diff":null},
                {"path":"from","kind":{"type":"update","move_path":"to"},"diff":null}
            ]}),
            &AtomicUsize::new(2048)
        ));
        let read = reply.finish("turn".into(), true);
        assert_eq!(read.unlisted_files, 1);
        assert_eq!(read.files.len(), 3);
        assert_eq!(read.files[0].edit_id, "1:tool");
        assert_eq!(read.files[0].file.root, ".");
        for (file, header) in
            read.files
                .iter()
                .zip(["new file mode", "deleted file mode", "rename from from"])
        {
            assert!(file.file.file.patch.contains(header));
            assert!(file.file.file.omitted.is_some());
        }
    }

    fn update(hunks: &str) -> Option<Change> {
        Some(Change::Update {
            hunks: hunks.into(),
            moved_to: None,
        })
    }

    async fn files_of(edits: Vec<Edit>) -> TurnFiles {
        ChangeReader::default()
            .admit(
                |admission| async move { turn_files(edits, Default::default(), &admission).await },
            )
            .await
            .unwrap()
    }

    #[test]
    fn reads_both_providers_move_spellings_and_skips_unapplied_edits() {
        let item = json!({"type":"fileChange","status":"completed","changes":[
            {"path":"/r/a.rs","kind":{"type":"update","move_path":"/r/b.rs"},"diff":"@@ -1 +1 @@\n-a\n+b\n\n\nMoved to: /r/b.rs"},
            {"path":"/r/c.rs","kind":{"type":"update","movePath":null},"diff":""},
            {"path":"/r/notebook.ipynb","kind":{"type":"update","movePath":null},"diff":null},
            {"path":"relative.rs","kind":{"type":"add"},"diff":"x\n"}
        ]});
        assert_eq!(
            recorded_edits(&item),
            vec![
                Edit {
                    path: "/r/a.rs".into(),
                    change: Some(Change::Update {
                        hunks: "@@ -1 +1 @@\n-a\n+b\n".into(),
                        moved_to: Some("/r/b.rs".into())
                    })
                },
                Edit {
                    path: "/r/c.rs".into(),
                    change: update("")
                },
                Edit {
                    path: "/r/notebook.ipynb".into(),
                    change: None
                },
            ]
        );
        let running = json!({"type":"fileChange","status":"inProgress","changes":[
            {"path":"/r/a.rs","kind":{"type":"add"},"diff":"x\n"}
        ]});
        assert!(recorded_edits(&running).is_empty());
    }

    #[test]
    fn reverses_gemini_edit_hunks() {
        for (old, new) in [
            ("a\nb\nc\nd\ne\nf\ng\nh\ni\n", "a\nb\nc\nd\nE\nf\ng\nh\ni\n"),
            ("b\nc\n", "a\nb\nc\n"),
            ("a\nb\n", "a\n"),
            ("a\nb", "a\nB"),
            ("a\nb\n", "completely different"),
            ("a\nx\nx\nb\n", "a\nx\nb\n"),
        ] {
            let patch = crate::providers::recorded_edit_hunk(old, new).unwrap();
            assert_eq!(reverse(new, &patch).as_deref(), Some(old), "{patch}");
        }
        assert!(crate::providers::recorded_edit_hunk("same", "same").is_none());
    }

    #[test]
    fn reverses_edits_including_insertions_deletions_and_missing_final_newlines() {
        let edits = "@@ -1,2 +1,2 @@\n one\n-two\n+TWO\n@@ -3,2 +3,2 @@\n three\n-4\n\\ No newline at end of file\n+four\n\\ No newline at end of file\n";
        assert_eq!(
            reverse("one\nTWO\nthree\nfour", edits).as_deref(),
            Some("one\ntwo\nthree\n4")
        );
        assert_eq!(
            reverse("a\nc\n", "@@ -1,2 +1 @@\n a\n-b\n").as_deref(),
            Some("a\nb\nc\n")
        );
        assert_eq!(
            reverse("a\nb\n", "@@ -1,0 +2 @@\n+b\n").as_deref(),
            Some("a\n")
        );
        assert_eq!(
            reverse("", "@@ -1,2 +0,0 @@\n-a\n-b\n").as_deref(),
            Some("a\nb\n")
        );
    }

    #[test]
    fn reversing_refuses_edits_the_file_no_longer_shows() {
        assert_eq!(reverse("a\nX\n", "@@ -1,2 +1,2 @@\n a\n-b\n+c\n"), None);
        assert_eq!(reverse("a\n", "@@ -5 +5 @@\n-b\n+c\n"), None);
        assert_eq!(
            reverse("a\n", "@@ -1 +1 @@\n-b\n"),
            None,
            "counts disagree with the hunk body"
        );
    }

    #[tokio::test]
    async fn several_edits_to_one_file_become_one_net_diff_inside_its_checkout() {
        let temporary = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(temporary.path()).unwrap();
        std::fs::create_dir_all(root.join(".git")).unwrap();
        std::fs::create_dir_all(root.join("src")).unwrap();
        let file = root.join("src/app.rs");
        std::fs::write(&file, "let a = 1;\nlet b = 3;\nlet c = 4;\n").unwrap();
        let path = file.to_string_lossy().into_owned();
        let edits = vec![
            Edit {
                path: path.clone(),
                change: update("@@ -1,2 +1,2 @@\n let a = 1;\n-let b = 2;\n+let b = 3;\n"),
            },
            Edit {
                path: path.clone(),
                change: update("@@ -2 +2,2 @@\n let b = 3;\n+let c = 4;\n"),
            },
            Edit {
                path: "/nonexistent-folder/notes.md".into(),
                change: Some(Change::Add("# Notes".into())),
            },
            Edit {
                path: "/nonexistent-folder/notebook.ipynb".into(),
                change: None,
            },
        ];

        let turn = files_of(edits).await;

        assert_eq!(
            turn.unlisted_files, 1,
            "the notebook edit recorded no content"
        );
        assert_eq!(turn.files.len(), 2);
        assert_eq!(turn.files[0].root, root.to_string_lossy());
        assert_eq!(
            turn.files[0].file.patch,
            "diff --git a/src/app.rs b/src/app.rs\n--- a/src/app.rs\n+++ b/src/app.rs\n@@ -1,2 +1,3 @@\n let a = 1;\n-let b = 2;\n+let b = 3;\n+let c = 4;\n"
        );
        assert_eq!(
            (turn.files[0].file.additions, turn.files[0].file.deletions),
            (2, 1)
        );
        assert_eq!(turn.files[1].root, "/nonexistent-folder");
        assert_eq!(
            turn.files[1].file.patch,
            "diff --git a/notes.md b/notes.md\nnew file mode 100644\n--- /dev/null\n+++ b/notes.md\n@@ -0,0 +1 @@\n+# Notes\n\\ No newline at end of file\n"
        );
    }

    #[tokio::test]
    async fn edits_that_no_longer_match_the_file_are_shown_one_by_one() {
        let temporary = tempfile::tempdir().unwrap();
        let file = temporary.path().join("a.txt");
        std::fs::write(&file, "changed by someone else\n").unwrap();
        let path = file.to_string_lossy().into_owned();
        let first = update("@@ -1 +1 @@\n-x\n+y\n");
        let second = update("@@ -1 +1 @@\n-y\n+z\n");

        let turn = files_of(vec![
            Edit {
                path: path.clone(),
                change: first,
            },
            Edit {
                path,
                change: second,
            },
        ])
        .await;

        assert_eq!(turn.files.len(), 2);
        assert!(turn.files[0].file.patch.ends_with("-x\n+y\n"));
        assert!(turn.files[1].file.patch.ends_with("-y\n+z\n"));
    }

    #[test]
    fn quotes_paths_like_git() {
        assert_eq!(quoted("a/", "dir/file name.rs"), "a/dir/file name.rs");
        assert_eq!(quoted("b/", "tab\there\"q"), "\"b/tab\\there\\\"q\"");
        assert_eq!(
            quoted("a/", "dokument/återbesök\u{1}.md"),
            "\"a/dokument/återbesök\\001.md\""
        );
    }
}
