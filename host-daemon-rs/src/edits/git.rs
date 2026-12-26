use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result, bail, ensure};
use nix::unistd::Pid;

use super::content::{Budget, Content};

const MAXIMUM_OUTPUT_BYTES: u64 = 8 * 1024 * 1024;
const MAXIMUM_WALKED_COMMITS: usize = 20;
const OUT_OF_TIME: &str = "the check ran out of time";
const CONFIGURATION: [&str; 5] = [
    "core.splitIndex=false",
    "splitIndex.sharedIndexExpire=never",
    "core.fsmonitor=false",
    "core.preloadIndex=false",
    "index.threads=1",
];

#[derive(Clone, Default)]
pub(super) struct Leash(Arc<Mutex<Leashed>>);

#[derive(Default)]
struct Leashed {
    groups: Vec<Pid>,
    expired: bool,
}

impl Leash {
    pub(super) fn expire(&self) {
        let mut leashed = self.0.lock().expect("Git processes poisoned");
        leashed.expired = true;
        for group in leashed.groups.drain(..) {
            crate::platform::process::kill_group(group);
        }
    }

    pub(super) fn ensure(&self) -> Result<()> {
        let leashed = self.0.lock().expect("Git processes poisoned");
        ensure!(!leashed.expired, OUT_OF_TIME);
        Ok(())
    }

    fn spawn(&self, command: &mut Command) -> Result<Running> {
        let mut leashed = self.0.lock().expect("Git processes poisoned");
        ensure!(!leashed.expired, OUT_OF_TIME);
        let child = command
            .process_group(0)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .context("Git could not run")?;
        let group = Pid::from_raw(i32::try_from(child.id())?);
        leashed.groups.push(group);
        Ok(Running {
            child,
            group,
            leash: self.clone(),
            finished: false,
        })
    }
}

pub(super) struct Leashing(pub(super) Leash);

impl Drop for Leashing {
    fn drop(&mut self) {
        self.0.expire();
    }
}

struct Running {
    child: Child,
    group: Pid,
    leash: Leash,
    finished: bool,
}

impl Running {
    fn finish(mut self) -> Result<()> {
        drop(self.child.stdin.take());
        let status = self.child.wait().context("Git did not finish")?;
        self.finished = true;
        ensure!(status.success(), "Git ended with {status}");
        Ok(())
    }

    fn output(&mut self) -> Result<ChildStdout> {
        self.child
            .stdout
            .take()
            .context("Git output is unavailable")
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        if !self.finished {
            crate::platform::process::kill_group(self.group);
            let _ = self.child.wait();
        }
        self.leash
            .0
            .lock()
            .expect("Git processes poisoned")
            .groups
            .retain(|group| *group != self.group);
    }
}

pub(super) struct Git<'a> {
    root: &'a Path,
    leash: &'a Leash,
}

pub(super) struct Status {
    pub(super) head: Option<String>,
    pub(super) files: BTreeMap<String, Dirty>,
}

pub(super) struct Dirty {
    pub(super) unmerged: bool,
    pub(super) unstaged: bool,
    pub(super) head: Option<String>,
    pub(super) index: Option<String>,
}

pub(super) struct TreeChange {
    pub(super) path: String,
    pub(super) before: Option<String>,
    pub(super) after: Option<String>,
}

pub(super) fn object(id: &str) -> Option<String> {
    (!id.bytes().all(|byte| byte == b'0')).then(|| id.to_owned())
}

impl<'a> Git<'a> {
    pub(super) fn new(root: &'a Path, leash: &'a Leash) -> Self {
        Self { root, leash }
    }

    fn command(&self, arguments: &[&str]) -> Command {
        let mut command = Command::new("git");
        command.arg("-C").arg(self.root);
        for setting in CONFIGURATION {
            command.args(["-c", setting]);
        }
        command
            .args(arguments)
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_OPTIONAL_LOCKS", "0")
            .env("LC_ALL", "C");
        command
    }

    fn read(&self, arguments: &[&str], input: &[u8]) -> Result<Vec<u8>> {
        let mut command = self.command(arguments);
        command.stdin(if input.is_empty() {
            Stdio::null()
        } else {
            Stdio::piped()
        });
        let mut running = self.leash.spawn(&mut command)?;
        if let Some(mut stdin) = running.child.stdin.take() {
            stdin.write_all(input)?;
        }
        let mut output = Vec::new();
        let count = running
            .output()?
            .take(MAXIMUM_OUTPUT_BYTES + 1)
            .read_to_end(&mut output)?;
        ensure!(
            count as u64 <= MAXIMUM_OUTPUT_BYTES,
            "Git reported too much to read"
        );
        running
            .finish()
            .with_context(|| format!("git {}", arguments.first().copied().unwrap_or_default()))?;
        Ok(output)
    }

    pub(super) fn status(&self) -> Result<Status> {
        let output = self.read(
            &[
                "status",
                "--porcelain=v2",
                "--branch",
                "--no-ahead-behind",
                "-z",
                "--untracked-files=all",
                "--no-renames",
                "--ignore-submodules=all",
            ],
            &[],
        )?;
        let mut head = None;
        let mut files = BTreeMap::new();
        for entry in output
            .split(|byte| *byte == 0)
            .filter_map(|line| std::str::from_utf8(line).ok())
        {
            if let Some(id) = entry.strip_prefix("# branch.oid ") {
                head = (id != "(initial)").then(|| id.to_owned());
            } else if entry.starts_with("1 ") {
                let fields: Vec<_> = entry.splitn(9, ' ').collect();
                let [_, states, module, _, _, _, head, index, path] = fields[..] else {
                    bail!("Git reported a changed file it did not describe");
                };
                if module.starts_with('N') {
                    files.insert(
                        path.to_owned(),
                        Dirty {
                            unmerged: false,
                            unstaged: !states.ends_with('.'),
                            head: object(head),
                            index: object(index),
                        },
                    );
                }
            } else if entry.starts_with("u ") {
                let path = entry
                    .splitn(11, ' ')
                    .nth(10)
                    .context("Git reported an unmerged file it did not describe")?;
                files.insert(
                    path.to_owned(),
                    Dirty {
                        unmerged: true,
                        unstaged: true,
                        head: None,
                        index: None,
                    },
                );
            } else if let Some(path) = entry.strip_prefix("? ")
                && !path.ends_with('/')
            {
                files.entry(path.to_owned()).or_insert(Dirty {
                    unmerged: false,
                    unstaged: true,
                    head: None,
                    index: None,
                });
            }
        }
        Ok(Status { head, files })
    }

    pub(super) fn tree_changes(
        &self,
        pairs: &[(Option<String>, String)],
    ) -> Result<Vec<Vec<TreeChange>>> {
        if pairs.is_empty() {
            return Ok(Vec::new());
        }
        let mut input = String::new();
        for (before, after) in pairs {
            input.push_str(after);
            if let Some(before) = before {
                input.push(' ');
                input.push_str(before);
            }
            input.push('\n');
        }
        let output = self.read(
            &[
                "diff-tree",
                "--stdin",
                "--always",
                "-r",
                "--root",
                "--no-renames",
                "--raw",
                "--no-abbrev",
                "-z",
            ],
            input.as_bytes(),
        )?;
        let mut changes: Vec<Vec<TreeChange>> = Vec::with_capacity(pairs.len());
        let mut fields = output
            .split(|byte| *byte == 0)
            .filter(|field| !field.is_empty());
        while let Some(field) = fields.next() {
            let Some(change) = field.strip_prefix(b":") else {
                changes.push(Vec::new());
                continue;
            };
            let path = fields
                .next()
                .context("Git compared a file without a name")?;
            let change: Vec<_> = std::str::from_utf8(change)?.split(' ').collect();
            let [before_mode, after_mode, before, after, _] = change[..] else {
                bail!("Git reported a comparison it did not describe");
            };
            if [before_mode, after_mode].contains(&"160000") {
                continue;
            }
            if let Ok(path) = std::str::from_utf8(path) {
                changes
                    .last_mut()
                    .context("Git compared a file outside a commit")?
                    .push(TreeChange {
                        path: path.to_owned(),
                        before: object(before),
                        after: object(after),
                    });
            }
        }
        ensure!(changes.len() == pairs.len(), "Git left out a commit");
        Ok(changes)
    }

    pub(super) fn objects(&self) -> Objects<'a> {
        Objects {
            root: self.root,
            leash: self.leash,
            session: None,
        }
    }
}

pub(super) struct Objects<'a> {
    root: &'a Path,
    leash: &'a Leash,
    session: Option<Session>,
}

struct Session {
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    _running: Running,
}

struct Commit {
    id: String,
    parents: Vec<String>,
    authored_at: i64,
    committed_at: i64,
}

impl Objects<'_> {
    fn ask(&mut self, request: &str, id: &str) -> Result<(&mut Session, u64)> {
        if self.session.is_none() {
            let git = Git::new(self.root, self.leash);
            let mut command = git.command(&["cat-file", "--batch-command"]);
            let mut running = self.leash.spawn(command.stdin(Stdio::piped()))?;
            self.session = Some(Session {
                input: running
                    .child
                    .stdin
                    .take()
                    .context("Git input is unavailable")?,
                output: BufReader::new(running.output()?),
                _running: running,
            });
        }
        let session = self.session.as_mut().expect("object session");
        writeln!(session.input, "{request} {id}")?;
        let mut line = String::new();
        session.output.read_line(&mut line)?;
        let size = line
            .trim_end()
            .strip_prefix(id)
            .and_then(|rest| rest.rsplit_once(' '))
            .and_then(|(_, size)| size.parse().ok())
            .with_context(|| format!("Git has no object {id}"))?;
        Ok((session, size))
    }

    fn contents(&mut self, id: &str) -> Result<Vec<u8>> {
        let (session, size) = self.ask("contents", id)?;
        let mut bytes = vec![0; usize::try_from(size)?];
        session.output.read_exact(&mut bytes)?;
        session.output.read_exact(&mut [0])?;
        Ok(bytes)
    }

    pub(super) fn blob(&mut self, id: Option<&str>, budget: &mut Budget) -> Result<Content> {
        let Some(id) = id else {
            return Ok(Content::Absent);
        };
        let (_, size) = self.ask("info", id)?;
        if !budget.take(size) {
            return Ok(Content::unread(id.as_bytes()));
        }
        Ok(Content::of(self.contents(id)?))
    }

    fn commit(&mut self, id: &str) -> Result<Commit> {
        let bytes = self.contents(id)?;
        let mut commit = Commit {
            id: id.to_owned(),
            parents: Vec::new(),
            authored_at: 0,
            committed_at: 0,
        };
        for line in bytes
            .split(|byte| *byte == b'\n')
            .take_while(|line| !line.is_empty())
        {
            let line = String::from_utf8_lossy(line);
            let time = |line: &str| {
                line.rsplit(' ')
                    .nth(1)
                    .and_then(|seconds| seconds.parse().ok())
                    .unwrap_or(0)
            };
            if let Some(parent) = line.strip_prefix("parent ") {
                commit.parents.push(parent.to_owned());
            } else if line.starts_with("author ") {
                commit.authored_at = time(&line);
            } else if line.starts_with("committer ") {
                commit.committed_at = time(&line);
            }
        }
        Ok(commit)
    }

    pub(super) fn authored_since(
        &mut self,
        since: i64,
        before: &str,
        after: &str,
    ) -> Result<Vec<(Option<String>, String)>> {
        let mut found = Vec::new();
        let mut seen = std::collections::HashSet::from([before.to_owned(), after.to_owned()]);
        let mut next = std::collections::VecDeque::from([after.to_owned()]);
        let mut walked = 0;
        while let Some(id) = next.pop_front() {
            walked += 1;
            ensure!(walked <= MAXIMUM_WALKED_COMMITS, "too many commits to walk");
            let commit = self.commit(&id)?;
            if commit.committed_at < since {
                continue;
            }
            for parent in &commit.parents {
                if seen.insert(parent.clone()) {
                    next.push_back(parent.clone());
                }
            }
            if commit.parents.len() < 2 && commit.authored_at >= since {
                found.push(commit);
            }
        }
        found.reverse();
        found.sort_by_key(|commit| commit.committed_at);
        Ok(found
            .into_iter()
            .map(|mut commit| (commit.parents.pop(), commit.id))
            .collect())
    }
}
