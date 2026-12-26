use std::collections::{BTreeSet, HashMap, HashSet};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, ensure};
use indexmap::{IndexMap, IndexSet};

use super::content::{Budget, Content, Stamp};
use super::folders;
use super::git::{Git, Leash, object};
use super::shared::{Position, SharedPage, Source};
use super::store::{Row, Store};
use crate::turns::TurnKey;

const MAXIMUM_WINDOWS: usize = 1024;
const MAXIMUM_CHECKOUTS: usize = 128;
const MAXIMUM_CHECKOUTS_PER_WINDOW: usize = 8;
const MAXIMUM_RETAINED_BYTES: usize = 64 * 1024 * 1024;
const MAXIMUM_COUNTED_COMMITS: usize = 4096;
const MAXIMUM_MOVES_BYTES: u64 = 256 * 1024;
const UNFINISHED_MERGE: [&str; 5] = [
    "MERGE_HEAD",
    "CHERRY_PICK_HEAD",
    "REBASE_HEAD",
    "rebase-merge",
    "SQUASH_MSG",
];

pub(crate) type Moment = i128;

#[derive(Debug, Default)]
pub(crate) struct Work {
    pub(crate) folder: Option<PathBuf>,
    pub(crate) command: String,
    pub(crate) files: Vec<PathBuf>,
}

struct Active {
    turn: String,
    began: Moment,
    folder: Option<PathBuf>,
}

struct Background {
    task: String,
    seen: bool,
}

struct Window {
    item: String,
    credits: Vec<TurnKey>,
    family: String,
    start: Moment,
    end: Option<Moment>,
    background: Option<Background>,
    named: Vec<PathBuf>,
    unchecked: BTreeSet<PathBuf>,
}

impl Window {
    fn thread(&self) -> &str {
        self.credits[0].thread_id()
    }

    fn holds(&self, moment: Moment) -> bool {
        self.start <= moment && self.end.is_none_or(|end| moment <= end)
    }
}

#[derive(Clone)]
struct Seen {
    stamp: Option<Stamp>,
    content: Content,
}

#[derive(Default)]
struct Checkout {
    identity: Option<(u64, u64, Option<std::time::SystemTime>)>,
    head: Option<String>,
    moves_read: Option<u64>,
    dirty: HashMap<String, Seen>,
}

impl Checkout {
    fn retained_bytes(&self) -> usize {
        self.dirty
            .values()
            .map(|seen| seen.content.retained_bytes())
            .sum()
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum MoveKind {
    Own,
    Joined,
    Switched,
}

struct Move {
    before: Option<String>,
    after: String,
    kind: MoveKind,
}

pub(super) struct Book {
    home: PathBuf,
    pub(super) store: Store,
    active: HashMap<String, Active>,
    running: HashMap<String, HashSet<String>>,
    windows: Vec<Window>,
    checkouts: IndexMap<PathBuf, Checkout>,
    counted: IndexSet<String>,
}

enum Author<'a> {
    Nobody,
    Contested,
    Window(&'a Window),
}

struct Findings {
    rows: Vec<Row>,
    contested: bool,
}

impl Findings {
    fn settle(
        &mut self,
        root: &Path,
        path: &str,
        author: &Author<'_>,
        before: Content,
        after: Content,
    ) -> bool {
        if before == after {
            return true;
        }
        match author {
            Author::Nobody => return false,
            Author::Contested => {
                self.contested = true;
                return false;
            }
            Author::Window(window) => self.rows.push(Row {
                at_ms: crate::time::unix_millis(),
                checkout: root.to_string_lossy().into_owned(),
                path: path.to_owned(),
                before,
                after,
                credits: window.credits.clone(),
            }),
        }
        true
    }
}

impl Book {
    pub(super) fn new(store: Store, home: PathBuf) -> Self {
        Self {
            home,
            store,
            active: HashMap::new(),
            running: HashMap::new(),
            windows: Vec::new(),
            checkouts: IndexMap::new(),
            counted: IndexSet::new(),
        }
    }

    pub(super) fn follows(&self, turn: &TurnKey) -> bool {
        self.active
            .get(turn.thread_id())
            .is_some_and(|active| active.turn == turn.turn_id())
    }

    pub(super) fn current(&self, thread: &str) -> (TurnKey, i64) {
        let began = self.active.get(thread).map(|active| {
            let began = i64::try_from(active.began.div_euclid(1_000_000)).unwrap_or(i64::MAX);
            (TurnKey::new(thread, &active.turn), began)
        });
        began.unwrap_or_else(|| (TurnKey::new(thread, ""), i64::MAX))
    }

    fn credits(&self, turn: &TurnKey, ancestors: &[String]) -> Vec<TurnKey> {
        std::iter::once(turn.clone())
            .chain(ancestors.iter().map(|thread| self.current(thread).0))
            .collect()
    }

    pub(super) fn receive(
        &mut self,
        turn: &TurnKey,
        began_ms: i64,
        ancestors: &[String],
        source: &Source,
        page: Option<SharedPage>,
    ) -> Result<HashSet<TurnKey>> {
        let credits = self.credits(turn, ancestors);
        let complete = page.as_ref().is_some_and(|page| page.complete);
        let found = match page {
            Some(page) => self.store.receive(&credits, began_ms, source, page)?,
            None => {
                let position = self.store.position(turn.thread_id(), &source.host)?;
                let working = Position {
                    working: true,
                    ..position.unwrap_or_default()
                };
                self.store
                    .set_position(turn.thread_id(), &source.host, working)?;
                false
            }
        };
        if !complete {
            self.store.mark_incomplete(&credits)?;
        } else if !found {
            return Ok(HashSet::new());
        }
        Ok(credits.into_iter().collect())
    }

    pub(super) fn begin_turn(
        &mut self,
        turn: &TurnKey,
        folder: Option<PathBuf>,
        at: Moment,
    ) -> BTreeSet<PathBuf> {
        let mut due = self.close(at, |window| window.thread() == turn.thread_id());
        due.extend(folder.as_deref().and_then(folders::checkout));
        self.active.insert(
            turn.thread_id().to_owned(),
            Active {
                turn: turn.turn_id().to_owned(),
                began: at,
                folder,
            },
        );
        due
    }

    pub(super) fn end_turn(&mut self, turn: &TurnKey, at: Moment) -> BTreeSet<PathBuf> {
        if self.follows(turn) {
            self.active.remove(turn.thread_id());
        }
        self.close(at, |window| window.credits[0] == *turn)
    }

    fn close(&mut self, at: Moment, ended: impl Fn(&Window) -> bool) -> BTreeSet<PathBuf> {
        let mut due = BTreeSet::new();
        for window in &mut self.windows {
            let running = self.running.get(window.thread());
            let continues = window.background.as_ref().is_some_and(|background| {
                running.is_some_and(|running| running.contains(&background.task))
            });
            if window.end.is_none() && !continues && ended(window) {
                due.extend(finish(window, at));
            }
        }
        due
    }

    pub(super) fn begin_work(
        &mut self,
        turn: &TurnKey,
        item: &str,
        work: Work,
        ancestors: &[String],
        at: Moment,
    ) -> Result<BTreeSet<PathBuf>> {
        if self
            .windows
            .iter()
            .any(|window| window.item == item && window.thread() == turn.thread_id())
        {
            return Ok(BTreeSet::new());
        }
        let active = self.active.get(turn.thread_id());
        let credits = self.credits(turn, ancestors);
        if self.windows.len() >= MAXIMUM_WINDOWS {
            self.store.mark_incomplete(&credits)?;
            return Ok(BTreeSet::new());
        }
        let folder = work
            .folder
            .as_deref()
            .or_else(|| active.and_then(|active| active.folder.as_deref()));
        let named = if work.files.is_empty() {
            folders::named(folder, &work.command, &self.home)
        } else {
            work.files
                .iter()
                .map(|file| folder.map_or_else(|| file.clone(), |folder| folder.join(file)))
                .collect()
        };
        let mut window = Window {
            item: item.to_owned(),
            family: ancestors
                .last()
                .map_or_else(|| turn.thread_id().to_owned(), Clone::clone),
            credits,
            start: at,
            end: None,
            background: None,
            named,
            unchecked: BTreeSet::new(),
        };
        locate(&mut window);
        let unknown = window
            .unchecked
            .iter()
            .filter(|root| !self.checkouts.contains_key(*root))
            .cloned()
            .collect();
        self.windows.push(window);
        Ok(unknown)
    }

    pub(super) fn end_work(
        &mut self,
        thread: &str,
        item: &str,
        background: Option<String>,
        at: Moment,
    ) -> BTreeSet<PathBuf> {
        let Some(window) = self.windows.iter_mut().find(|window| {
            window.item == item && window.end.is_none() && window.thread() == thread
        }) else {
            return BTreeSet::new();
        };
        if let Some(task) = background {
            let seen = self
                .running
                .get(thread)
                .is_some_and(|running| running.contains(&task));
            window.background = Some(Background { task, seen });
            locate(window);
            return window.unchecked.clone();
        }
        finish(window, at)
    }

    pub(super) fn background(
        &mut self,
        thread: &str,
        running: HashSet<String>,
        stopped: bool,
        at: Moment,
    ) -> BTreeSet<PathBuf> {
        let mut due = BTreeSet::new();
        for window in &mut self.windows {
            if window.thread() != thread || window.end.is_some() {
                continue;
            }
            let Some(background) = &mut window.background else {
                continue;
            };
            let listed = running.contains(&background.task);
            background.seen |= listed;
            if stopped || (background.seen && !listed) {
                due.extend(finish(window, at));
            }
        }
        if running.is_empty() {
            self.running.remove(thread);
        } else {
            self.running.insert(thread.to_owned(), running);
        }
        due
    }

    pub(super) fn awaits(&self, turn: &TurnKey) -> bool {
        self.windows
            .iter()
            .any(|window| window.end.is_some() && window.credits.contains(turn))
    }

    pub(super) fn check(&mut self, root: &Path, leash: &Leash) -> Result<HashSet<TurnKey>> {
        let windows: Vec<_> = self
            .windows
            .iter()
            .filter(|window| window.unchecked.contains(root))
            .collect();
        let affected: HashSet<TurnKey> = windows
            .iter()
            .flat_map(|window| window.credits.iter().cloned())
            .collect();
        let found = if std::fs::symlink_metadata(root.join(".git")).is_ok() {
            examine(
                root,
                &windows,
                &mut self.checkouts,
                &mut self.counted,
                &self.store,
                leash,
            )
        } else {
            Ok(Findings {
                rows: Vec::new(),
                contested: false,
            })
        };
        for window in &mut self.windows {
            if window.end.is_some() {
                window.unchecked.remove(root);
            }
        }
        self.windows
            .retain(|window| window.end.is_none() || !window.unchecked.is_empty());
        let touched = match found {
            Ok(found) => {
                self.store.append(&found.rows)?;
                if found.contested {
                    self.store.mark_incomplete(&affected)?;
                    affected
                } else {
                    found.rows.into_iter().flat_map(|row| row.credits).collect()
                }
            }
            Err(error) => {
                tracing::warn!(root = %root.display(), error = %format!("{error:#}"), "could not check a checkout for edits");
                self.checkouts.shift_remove(root);
                self.store.mark_incomplete(&affected)?;
                affected
            }
        };
        self.retain_recent_checkouts(root);
        Ok(touched)
    }

    fn retain_recent_checkouts(&mut self, current: &Path) {
        let mut bytes: usize = self.checkouts.values().map(Checkout::retained_bytes).sum();
        while (self.checkouts.len() > MAXIMUM_CHECKOUTS || bytes > MAXIMUM_RETAINED_BYTES)
            && let Some((root, oldest)) = self.checkouts.shift_remove_index(0)
        {
            bytes -= oldest.retained_bytes();
            if root == current {
                return;
            }
        }
    }

    pub(super) fn lose_events(&mut self) -> Result<HashSet<TurnKey>> {
        let turns: HashSet<_> = self
            .active
            .iter()
            .map(|(thread, active)| TurnKey::new(thread, &active.turn))
            .collect();
        self.store.mark_incomplete(&turns)?;
        Ok(turns)
    }
}

fn locate(window: &mut Window) {
    for path in &window.named {
        if window.unchecked.len() >= MAXIMUM_CHECKOUTS_PER_WINDOW {
            return;
        }
        window.unchecked.extend(folders::checkout(path));
    }
}

fn finish(window: &mut Window, at: Moment) -> BTreeSet<PathBuf> {
    window.end = Some(at);
    locate(window);
    window.unchecked.clone()
}

fn author<'a>(root: &Path, path: &str, windows: &[&'a Window]) -> Author<'a> {
    let changed_at = root
        .join(path)
        .ancestors()
        .find_map(Stamp::of)
        .map(|stamp| stamp.changed_at);
    let Some(window) = changed_at.and_then(|moment| {
        windows
            .iter()
            .filter(|window| window.holds(moment))
            .max_by_key(|window| window.start)
    }) else {
        return Author::Nobody;
    };
    if windows.iter().any(|other| other.family != window.family) {
        Author::Contested
    } else {
        Author::Window(window)
    }
}

fn git_directory(root: &Path) -> Result<PathBuf> {
    let link = root.join(".git");
    if std::fs::symlink_metadata(&link)?.is_dir() {
        return Ok(link);
    }
    let text = std::fs::read_to_string(&link)?;
    let target = text
        .strip_prefix("gitdir:")
        .context("unknown Git directory link")?
        .trim();
    Ok(root.join(target))
}

fn examine(
    root: &Path,
    windows: &[&Window],
    checkouts: &mut IndexMap<PathBuf, Checkout>,
    counted: &mut IndexSet<String>,
    store: &Store,
    leash: &Leash,
) -> Result<Findings> {
    let metadata = std::fs::symlink_metadata(root.join(".git"))?;
    let identity = Some((metadata.dev(), metadata.ino(), metadata.created().ok()));
    let mut checkout = checkouts
        .shift_remove(root)
        .filter(|checkout| checkout.identity == identity)
        .unwrap_or_default();
    let is_new = checkout.identity.is_none();
    checkout.identity = identity;
    let git_directory = git_directory(root)?;
    let mut found = Findings {
        rows: Vec::new(),
        contested: false,
    };

    let git = Git::new(root, leash);
    let status = git.status()?;
    let since = windows.iter().map(|window| window.start).min();
    let (latest, moves) = read_moves(&git_directory, &mut checkout.moves_read, since)?;
    let switched = moves.iter().any(|step| step.kind == MoveKind::Switched);
    if !is_new && checkout.head != status.head && moves.is_empty() {
        found.contested = !windows.is_empty();
    }
    checkout.head = latest.or(status.head);

    let mut objects = git.objects();
    let mut budget = Budget::default();
    let gone: Vec<_> = windows
        .iter()
        .flat_map(|window| window.named.iter().map(|path| (window.start, path)))
        .filter(|(_, path)| std::fs::symlink_metadata(path).is_err())
        .collect();
    let gone_since = gone.iter().map(|(start, _)| *start).min();
    let gone_root = gone
        .iter()
        .find_map(|(_, path)| checkouts.contains_key(*path).then(|| (*path).clone()));

    let mut commits = Vec::new();
    let mut is_merged = Vec::new();
    for step in &moves {
        if step.kind == MoveKind::Own {
            counted.insert(step.after.clone());
            commits.push((step.before.clone(), step.after.clone()));
            is_merged.push(false);
        } else if let (Some(since), Some(before)) = (gone_since, &step.before) {
            let since = i64::try_from(since.div_euclid(1_000_000_000))?;
            for commit in objects.authored_since(since, before, &step.after)? {
                if counted.insert(commit.1.clone()) {
                    commits.push(commit);
                    is_merged.push(true);
                }
            }
        }
    }
    while counted.len() > MAXIMUM_COUNTED_COMMITS {
        counted.shift_remove_index(0);
    }

    let mut old = std::mem::take(&mut checkout.dirty);
    let mut committed = HashSet::new();
    let changes = git.tree_changes(&commits)?;
    for (merged, files) in is_merged.into_iter().zip(changes) {
        for file in files {
            let author = author(root, &file.path, windows);
            if matches!(author, Author::Nobody) {
                continue;
            }
            let after = objects.blob(file.after.as_deref(), &mut budget)?;
            let gone = gone_root
                .as_ref()
                .filter(|_| merged)
                .and_then(|root| Some((root, &mut checkouts.get_mut(root)?.dirty)));
            let known = match &gone {
                Some((_, dirty)) => dirty.get(&file.path),
                None if merged => None,
                None => old.get(&file.path),
            };
            let before = match known {
                Some(seen) => seen.content.clone(),
                None => objects.blob(file.before.as_deref(), &mut budget)?,
            };
            let place = gone.as_ref().map_or(root, |(root, _)| root.as_path());
            if !found.settle(place, &file.path, &author, before, after.clone()) {
                continue;
            }
            let seen = Seen {
                stamp: None,
                content: after,
            };
            match gone {
                Some((_, dirty)) => {
                    dirty.insert(file.path, seen);
                }
                None if merged => {}
                None => {
                    committed.insert(file.path.clone());
                    old.insert(file.path, seen);
                }
            }
        }
    }

    let is_merging = UNFINISHED_MERGE
        .iter()
        .any(|name| std::fs::symlink_metadata(git_directory.join(name)).is_ok());
    let mut dirty: Vec<_> = status
        .files
        .iter()
        .map(|(path, state)| (path, state, author(root, path, windows)))
        .collect();
    dirty.sort_by_key(|(_, _, author)| matches!(author, Author::Nobody));
    let mut now = HashMap::with_capacity(dirty.len());
    for (path, state, author) in dirty {
        let stamp = Stamp::of(&root.join(path));
        let seen = match old.get(path) {
            Some(seen)
                if seen.stamp.is_some()
                    && seen.stamp == stamp
                    && !matches!(seen.content, Content::Unread(_)) =>
            {
                seen.clone()
            }
            _ => Seen {
                stamp,
                content: Content::read(&root.join(path), &mut budget),
            },
        };
        let is_theirs = (is_merging && (state.unmerged || !state.unstaged))
            || (switched && old.contains_key(path));
        if !is_theirs && !matches!(author, Author::Nobody) {
            let before = match old.get(path) {
                Some(seen) => seen.content.clone(),
                None => {
                    let id = if is_merging {
                        &state.index
                    } else {
                        &state.head
                    };
                    let base = objects.blob(id.as_deref(), &mut budget)?;
                    let recorded = if is_new {
                        store.recorded_from(&root.to_string_lossy(), path)?
                    } else {
                        None
                    };
                    match recorded {
                        Some((start, end)) if start.is(&base) => {
                            store.content(end)?.unwrap_or(base)
                        }
                        _ => base,
                    }
                }
            };
            found.settle(root, path, &author, before, seen.content.clone());
        }
        now.insert(path.clone(), seen);
    }

    if !is_merging {
        for (path, seen) in &old {
            if status.files.contains_key(path) || committed.contains(path) {
                continue;
            }
            let author = author(root, path, windows);
            if matches!(author, Author::Nobody) {
                continue;
            }
            let content = Content::read(&root.join(path), &mut budget);
            let is_undone = moves.iter().all(|step| step.kind == MoveKind::Own)
                || store
                    .recorded_from(&root.to_string_lossy(), path)?
                    .is_some_and(|(start, _)| start.is(&content));
            if is_undone {
                found.settle(root, path, &author, seen.content.clone(), content);
            }
        }
    }
    checkout.dirty = now;
    checkouts.insert(root.to_owned(), checkout);
    Ok(found)
}

fn read_moves(
    git_directory: &Path,
    position: &mut Option<u64>,
    since: Option<Moment>,
) -> Result<(Option<String>, Vec<Move>)> {
    use std::io::{Read, Seek, SeekFrom};

    let mut file = match std::fs::File::open(git_directory.join("logs/HEAD")) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            *position = Some(0);
            return Ok((None, Vec::new()));
        }
        Err(error) => return Err(error).context("could not read where HEAD has been"),
    };
    let length = file.metadata()?.len();
    let known = position.filter(|position| *position <= length);
    let start = known.unwrap_or_else(|| length.saturating_sub(MAXIMUM_MOVES_BYTES));
    ensure!(
        length - start <= MAXIMUM_MOVES_BYTES,
        "HEAD moved too often"
    );
    file.seek(SeekFrom::Start(start))?;
    let mut bytes = Vec::new();
    file.take(length - start).read_to_end(&mut bytes)?;
    *position = Some(length);
    let earliest = match (known, since) {
        (Some(_), _) => i64::MIN,
        (None, Some(since)) => i64::try_from(since.div_euclid(1_000_000_000))?,
        (None, None) => i64::MAX,
    };
    let mut latest = None;
    let mut moves = Vec::new();
    for line in String::from_utf8_lossy(&bytes).lines() {
        let Some((at, step)) = parse_move(line) else {
            continue;
        };
        latest = Some(step.after.clone());
        if at >= earliest && step.before.as_ref() != Some(&step.after) {
            moves.push(step);
        }
    }
    Ok((latest, moves))
}

fn parse_move(line: &str) -> Option<(i64, Move)> {
    let (step, message) = line.split_once('\t').unwrap_or((line, ""));
    let mut fields = step.splitn(3, ' ');
    let (before, after, by) = (fields.next()?, fields.next()?, fields.next()?);
    let action = message.split(':').next().unwrap_or_default();
    let kind = if !action.starts_with("commit") && !action.starts_with("revert") {
        MoveKind::Switched
    } else if action.contains("merge") || action.contains("cherry-pick") {
        MoveKind::Joined
    } else {
        MoveKind::Own
    };
    Some((
        by.rsplit(' ').nth(1)?.parse().ok()?,
        Move {
            before: object(before),
            after: after.to_owned(),
            kind,
        },
    ))
}
