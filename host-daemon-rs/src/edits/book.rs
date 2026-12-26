use std::collections::{BTreeSet, HashMap, HashSet};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, ensure};
use indexmap::{IndexMap, IndexSet};

use super::content::{Budget, Content, Place, Stamp};
use super::folders;
use super::git::{Git, Leash, object};
use super::shared::{SharedPage, Source};
use super::store::{Row, Store};
use crate::turns::TurnKey;

const MAXIMUM_WINDOWS: usize = 1024;
const MAXIMUM_CHECKOUTS: usize = 128;
const MAXIMUM_CHECKOUTS_PER_WINDOW: usize = 8;
const MAXIMUM_RETAINED_BYTES: usize = 64 * 1024 * 1024;
const MAXIMUM_REMEMBERED: usize = 4096;
const NANOSECONDS: Moment = 1_000_000_000;
pub(super) const ANNOUNCEMENT_DELAY: Moment = NANOSECONDS / 2;
const UNKNOWN_START: Moment = 0;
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

#[derive(Clone, Debug)]
pub(crate) struct Ancestor {
    pub(crate) thread: String,
    pub(crate) running: Option<String>,
}

pub(super) struct Ended {
    pub(super) work: Work,
    pub(super) ancestors: Vec<Ancestor>,
    pub(super) background: Option<String>,
    pub(super) started_at: Option<Moment>,
    pub(super) at: Moment,
}

#[derive(Default)]
pub(super) struct Outcome {
    pub(super) due: BTreeSet<PathBuf>,
    pub(super) touched: HashSet<TurnKey>,
}

impl Outcome {
    pub(super) fn due(due: BTreeSet<PathBuf>) -> Self {
        Self {
            due,
            touched: HashSet::new(),
        }
    }

    pub(super) fn and(mut self, due: BTreeSet<PathBuf>) -> Self {
        self.due.extend(due);
        self
    }
}

pub(super) enum Checked {
    Postponed,
    Done(HashSet<TurnKey>),
}

#[derive(Clone, Copy)]
pub(super) struct Fence {
    pub(super) settled_before: Moment,
    pub(super) may_postpone: bool,
}

struct Active {
    turn: String,
    began: Moment,
    folder: Option<PathBuf>,
}

struct Span {
    began: Moment,
    ended: Moment,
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
    adds_worktree: bool,
    copies_commits: bool,
    checkouts: BTreeSet<PathBuf>,
    unchecked: BTreeSet<PathBuf>,
}

impl Window {
    fn thread(&self) -> &str {
        self.credits[0].thread_id()
    }

    fn opened(&self) -> Moment {
        self.start - ANNOUNCEMENT_DELAY
    }

    fn holds(&self, moment: Moment) -> bool {
        self.opened() <= moment && self.end.is_none_or(|end| moment <= end)
    }

    fn holds_second(&self, second: i64) -> bool {
        let of = |moment: Moment| moment.div_euclid(NANOSECONDS);
        of(self.opened()) <= second.into()
            && self.end.is_none_or(|end| Moment::from(second) <= of(end))
    }

    fn gone(&self, known: &IndexMap<PathBuf, Checkout>) -> Option<PathBuf> {
        let is_gone = |path: &Path| std::fs::symlink_metadata(path).is_err();
        self.checkouts
            .iter()
            .find(|root| is_gone(root))
            .cloned()
            .or_else(|| {
                self.named
                    .iter()
                    .filter(|path| is_gone(path))
                    .find_map(|path| {
                        let root = path.ancestors().find(|root| known.contains_key(*root));
                        root.or_else(|| self.adds_worktree.then_some(path))
                            .filter(|root| is_gone(root))
                            .map(Path::to_path_buf)
                    })
            })
    }
}

#[derive(Clone)]
struct Seen {
    stamp: Option<Stamp>,
    content: Content,
}

impl Seen {
    fn unstamped(content: Content) -> Self {
        Self {
            stamp: None,
            content,
        }
    }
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
            .iter()
            .map(|(path, seen)| path.len() + size_of::<Seen>() + seen.content.retained_bytes())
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
    at: i64,
    offset: u64,
    before: Option<String>,
    after: String,
    kind: MoveKind,
}

#[derive(Default)]
struct Turns {
    active: HashMap<String, Active>,
    ended: IndexMap<TurnKey, Span>,
}

impl Turns {
    fn has(&self, turn: &TurnKey) -> bool {
        let active = self.active.get(turn.thread_id());
        active.is_some_and(|active| active.turn == turn.turn_id()) || self.ended.contains_key(turn)
    }

    fn date(&mut self, turn: &TurnKey, at: Moment) {
        if let Some(active) = self.active.get_mut(turn.thread_id())
            && active.turn == turn.turn_id()
            && active.began == UNKNOWN_START
        {
            active.began = at;
        }
    }

    fn end(&mut self, turn: &TurnKey, at: Moment) {
        let active = self.active.get(turn.thread_id());
        if active.is_none_or(|active| active.turn != turn.turn_id()) {
            return;
        }
        if let Some(active) = self.active.remove(turn.thread_id()) {
            let span = Span {
                began: active.began,
                ended: at,
            };
            self.ended.insert(turn.clone(), span);
        }
        if self.ended.len() > MAXIMUM_REMEMBERED {
            self.ended.shift_remove_index(0);
        }
    }

    fn current(&self, thread: &str) -> (TurnKey, i64) {
        self.active.get(thread).map_or_else(
            || (TurnKey::new(thread, ""), i64::MAX),
            |active| {
                let turn = TurnKey::new(thread, &active.turn);
                (turn, milliseconds(active.began))
            },
        )
    }

    fn at(&self, thread: &str, moment: Moment) -> TurnKey {
        if let Some(active) = self.active.get(thread)
            && active.began <= moment
        {
            return TurnKey::new(thread, &active.turn);
        }
        self.ended
            .iter()
            .rev()
            .find(|(turn, span)| {
                turn.thread_id() == thread && span.began <= moment && moment <= span.ended
            })
            .map_or_else(|| TurnKey::new(thread, ""), |(turn, _)| turn.clone())
    }

    fn credits(&self, turn: TurnKey, ancestors: &[Ancestor], at: Moment) -> Vec<TurnKey> {
        let ancestors = ancestors
            .iter()
            .map(|ancestor| self.at(&ancestor.thread, at));
        std::iter::once(turn).chain(ancestors).collect()
    }
}

pub(super) struct Book {
    home: PathBuf,
    pub(super) store: Store,
    turns: Turns,
    running: HashMap<String, HashSet<String>>,
    windows: Vec<Window>,
    finished: IndexSet<(String, String)>,
    checkouts: IndexMap<PathBuf, Checkout>,
    counted: IndexSet<String>,
}

enum Author<'a> {
    Nobody,
    Contested,
    Window(&'a Window),
}

#[derive(Default)]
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
            Author::Window(window) if window.copies_commits => {
                self.contested = true;
                return false;
            }
            Author::Window(window) => self.rows.push(Row {
                at_ms: milliseconds(window.start),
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
            turns: Turns::default(),
            running: HashMap::new(),
            windows: Vec::new(),
            finished: IndexSet::new(),
            checkouts: IndexMap::new(),
            counted: IndexSet::new(),
        }
    }

    pub(super) fn current(&self, thread: &str) -> (TurnKey, i64) {
        self.turns.current(thread)
    }

    fn adopt(&mut self, ancestors: &[Ancestor], at: Moment) -> BTreeSet<PathBuf> {
        let mut due = BTreeSet::new();
        for ancestor in ancestors {
            if let Some(turn) = &ancestor.running
                && !self.turns.active.contains_key(&ancestor.thread)
            {
                due.extend(self.resume_turn(&TurnKey::new(&ancestor.thread, turn), None, at));
            }
        }
        due
    }

    pub(super) fn receive(
        &mut self,
        turn: &TurnKey,
        ancestors: &[Ancestor],
        source: &Source,
        page: SharedPage,
    ) -> Result<HashSet<TurnKey>> {
        let complete = page.complete;
        let turns = &self.turns;
        let mut touched = self
            .store
            .receive(turn.thread_id(), source, page, |at_ms| {
                let at = Moment::from(at_ms) * 1_000_000;
                turns.credits(turns.at(turn.thread_id(), at), ancestors, at)
            })?;
        if !complete {
            touched.extend(self.miss(turn, ancestors)?);
        }
        Ok(touched)
    }

    pub(super) fn miss(
        &mut self,
        turn: &TurnKey,
        ancestors: &[Ancestor],
    ) -> Result<HashSet<TurnKey>> {
        let span = self.turns.ended.get(turn);
        let at = span.map_or(Moment::MAX, |span| span.ended);
        let credits = self.turns.credits(turn.clone(), ancestors, at);
        self.store.mark_incomplete(&credits)?;
        Ok(credits.into_iter().collect())
    }

    pub(super) fn begin_turn(
        &mut self,
        turn: &TurnKey,
        folder: Option<PathBuf>,
        at: Moment,
    ) -> BTreeSet<PathBuf> {
        if self.turns.has(turn) {
            self.turns.date(turn, at);
            return BTreeSet::new();
        }
        let mut due = self.close(at, |window| window.thread() == turn.thread_id());
        due.extend(folder.as_deref().and_then(folders::checkout));
        self.turns.active.insert(
            turn.thread_id().to_owned(),
            Active {
                turn: turn.turn_id().to_owned(),
                began: at,
                folder,
            },
        );
        due
    }

    pub(super) fn resume_turn(
        &mut self,
        turn: &TurnKey,
        folder: Option<PathBuf>,
        at: Moment,
    ) -> BTreeSet<PathBuf> {
        if self.turns.has(turn) {
            return BTreeSet::new();
        }
        let due = self.begin_turn(turn, folder, at);
        if let Some(active) = self.turns.active.get_mut(turn.thread_id()) {
            active.began = UNKNOWN_START;
        }
        due
    }

    pub(super) fn end_turn(&mut self, turn: &TurnKey, at: Moment) -> BTreeSet<PathBuf> {
        self.turns.end(turn, at);
        self.close(at, |window| window.credits[0] == *turn)
    }

    fn close(&mut self, at: Moment, ended: impl Fn(&Window) -> bool) -> BTreeSet<PathBuf> {
        let running = &self.running;
        let is_over = |window: &Window| {
            let continues = window.background.as_ref().is_some_and(|background| {
                running
                    .get(window.thread())
                    .is_some_and(|running| running.contains(&background.task))
            });
            !continues && ended(window)
        };
        finish(&mut self.windows, &mut self.finished, at, is_over)
    }

    pub(super) fn begin_work(
        &mut self,
        turn: &TurnKey,
        item: &str,
        work: Work,
        ancestors: &[Ancestor],
        at: Moment,
    ) -> Result<Outcome> {
        let known = (turn.thread_id().to_owned(), item.to_owned());
        if self.finished.contains(&known)
            || self
                .windows
                .iter()
                .any(|window| window.item == item && window.thread() == turn.thread_id())
        {
            return Ok(Outcome::default());
        }
        let mut due = self.adopt(ancestors, at);
        let credits = self.turns.credits(turn.clone(), ancestors, at);
        if self.windows.len() >= MAXIMUM_WINDOWS {
            self.store.mark_incomplete(&credits)?;
            return Ok(Outcome {
                due,
                touched: credits.into_iter().collect(),
            });
        }
        let active = self.turns.active.get(turn.thread_id());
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
                .map_or(turn.thread_id(), |ancestor| &ancestor.thread)
                .to_owned(),
            credits,
            start: at,
            end: None,
            background: None,
            named,
            adds_worktree: work.command.contains("worktree add"),
            copies_commits: copies_commits(&work.command),
            checkouts: BTreeSet::new(),
            unchecked: BTreeSet::new(),
        };
        locate(&mut window);
        let unknown = |root: &&PathBuf| !self.checkouts.contains_key(*root);
        due.extend(window.unchecked.iter().filter(unknown).cloned());
        self.windows.push(window);
        Ok(Outcome::due(due))
    }

    pub(super) fn end_work(&mut self, turn: &TurnKey, item: &str, ended: Ended) -> Result<Outcome> {
        let known = (turn.thread_id().to_owned(), item.to_owned());
        if self.finished.contains(&known) {
            return Ok(Outcome::default());
        }
        let is_it = |window: &Window| window.item == item && window.thread() == turn.thread_id();
        let mut outcome = Outcome::default();
        if !self.windows.iter().any(is_it) {
            let Some(started_at) = ended.started_at else {
                remember(&mut self.finished, known);
                let due = self.adopt(&ended.ancestors, ended.at);
                let touched = self.miss(turn, &ended.ancestors)?;
                return Ok(Outcome { due, touched });
            };
            outcome = self.begin_work(turn, item, ended.work, &ended.ancestors, started_at)?;
        }
        outcome.due.extend(match ended.background {
            Some(task) => {
                let running = self.running.get(turn.thread_id());
                let seen = running.is_some_and(|running| running.contains(&task));
                let window = self.windows.iter_mut().find(|window| is_it(window));
                window.map_or_else(BTreeSet::new, |window| {
                    window.background = Some(Background { task, seen });
                    locate(window);
                    window.unchecked.clone()
                })
            }
            None => finish(&mut self.windows, &mut self.finished, ended.at, is_it),
        });
        Ok(outcome)
    }

    pub(super) fn background(
        &mut self,
        thread: &str,
        running: HashSet<String>,
        stopped: bool,
        at: Moment,
    ) -> BTreeSet<PathBuf> {
        for window in &mut self.windows {
            if window.thread() == thread
                && let Some(background) = &mut window.background
            {
                background.seen |= running.contains(&background.task);
            }
        }
        let is_over = |window: &Window| {
            window.thread() == thread
                && window.background.as_ref().is_some_and(|background| {
                    stopped || (background.seen && !running.contains(&background.task))
                })
        };
        let due = finish(&mut self.windows, &mut self.finished, at, is_over);
        if running.is_empty() {
            self.running.remove(thread);
        } else {
            self.running.insert(thread.to_owned(), running);
        }
        due
    }

    pub(super) fn awaits(&self, is_wanted: impl Fn(&TurnKey) -> bool) -> bool {
        self.windows
            .iter()
            .any(|window| window.end.is_some() && window.credits.iter().any(&is_wanted))
    }

    pub(super) fn check(&mut self, root: &Path, fence: Fence, leash: &Leash) -> Result<Checked> {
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
                fence,
                leash,
            )
        } else {
            Ok(Some(Findings::default()))
        };
        if matches!(found, Ok(None)) {
            return Ok(Checked::Postponed);
        }
        for window in &mut self.windows {
            if window.end.is_some() {
                window.unchecked.remove(root);
            }
        }
        self.windows
            .retain(|window| window.end.is_none() || !window.unchecked.is_empty());
        let touched = match found.map(Option::unwrap_or_default) {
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
        Ok(Checked::Done(touched))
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
            .turns
            .active
            .iter()
            .map(|(thread, active)| TurnKey::new(thread, &active.turn))
            .collect();
        self.store.mark_incomplete(&turns)?;
        Ok(turns)
    }
}

fn milliseconds(moment: Moment) -> i64 {
    i64::try_from(moment.div_euclid(1_000_000)).unwrap_or(i64::MAX)
}

fn remember(finished: &mut IndexSet<(String, String)>, item: (String, String)) {
    finished.insert(item);
    if finished.len() > MAXIMUM_REMEMBERED {
        finished.shift_remove_index(0);
    }
}

fn copies_commits(command: &str) -> bool {
    let has = |text| command.contains(text);
    has("--squash") || (has("cherry-pick") && (has(" -n") || has("--no-commit")))
}

fn locate(window: &mut Window) {
    for path in &window.named {
        if window.unchecked.len() >= MAXIMUM_CHECKOUTS_PER_WINDOW {
            return;
        }
        if let Some(root) = folders::checkout(path) {
            window.checkouts.insert(root.clone());
            window.unchecked.insert(root);
        }
    }
}

fn finish(
    windows: &mut Vec<Window>,
    finished: &mut IndexSet<(String, String)>,
    at: Moment,
    is_over: impl Fn(&Window) -> bool,
) -> BTreeSet<PathBuf> {
    let mut due = BTreeSet::new();
    for window in windows.iter_mut() {
        if window.end.is_none() && is_over(window) {
            window.end = Some(at);
            locate(window);
            due.extend(window.unchecked.iter().cloned());
            remember(finished, (window.thread().to_owned(), window.item.clone()));
        }
    }
    windows.retain(|window| window.end.is_none() || !window.unchecked.is_empty());
    due
}

fn author<'a>(place: &Place, windows: &[&'a Window]) -> Author<'a> {
    let Some(window) = place.changed_at.and_then(|moment| {
        windows
            .iter()
            .filter(|window| window.holds(moment))
            .max_by_key(|window| (window.start <= moment, window.start))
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

#[derive(Clone, Copy, PartialEq, Eq)]
enum Origin {
    Own,
    Landed,
    Foreign,
}

fn examine(
    root: &Path,
    windows: &[&Window],
    checkouts: &mut IndexMap<PathBuf, Checkout>,
    counted: &mut IndexSet<String>,
    store: &Store,
    fence: Fence,
    leash: &Leash,
) -> Result<Option<Findings>> {
    let metadata = std::fs::symlink_metadata(root.join(".git"))?;
    let identity = Some((metadata.dev(), metadata.ino(), metadata.created().ok()));
    let known = checkouts
        .get(root)
        .filter(|checkout| checkout.identity == identity);
    let is_new = known.is_none();
    let git_directory = git_directory(root)?;
    let mut found = Findings::default();

    let git = Git::new(root, leash);
    let status = git.status()?;
    let since = windows.iter().map(|window| window.opened()).min();
    let mut moves = read_moves(
        &git_directory,
        known.and_then(|checkout| checkout.moves_read),
        since.unwrap_or(fence.settled_before),
    )?;
    let is_held = |step: &Move| windows.iter().any(|window| window.holds_second(step.at));
    let is_recent = |moment: Moment| moment > fence.settled_before;
    let unsettled = moves
        .steps
        .iter()
        .position(|step| !is_held(step) && is_recent(Moment::from(step.at + 1) * NANOSECONDS));
    let is_first_look = is_new && windows.is_empty();
    if let Some(index) = unsettled {
        if fence.may_postpone && !is_first_look {
            return Ok(None);
        }
        let step = &moves.steps[index];
        (moves.end, moves.latest) = (step.offset, step.before.clone());
        moves.steps.truncate(index);
        found.contested = !windows.is_empty();
    }
    if is_first_look {
        moves.steps.clear();
    }
    if known.is_some_and(|checkout| checkout.head != status.head) && moves.steps.is_empty() {
        found.contested |= !windows.is_empty();
    }

    let mut objects = git.objects();
    let gone = windows
        .iter()
        .filter_map(|window| Some((window.opened(), window.gone(checkouts)?)))
        .min();
    let has_baseline = known.is_some_and(|checkout| !checkout.dirty.is_empty());
    let (mut origins, mut commits) = (Vec::new(), Vec::new());
    for step in &moves.steps {
        let commit = (step.before.clone(), step.after.clone());
        if !is_held(step) {
            if has_baseline && step.kind != MoveKind::Switched {
                origins.push(Origin::Foreign);
                commits.push(commit);
            }
        } else if step.kind == MoveKind::Own {
            origins.push(Origin::Own);
            commits.push(commit);
        } else if let (Some((since, _)), Some(before)) = (&gone, &step.before) {
            let since = i64::try_from(since.div_euclid(NANOSECONDS))?;
            for commit in objects.authored_since(since, before, &step.after)? {
                if !counted.contains(&commit.1) && !commits.contains(&commit) {
                    origins.push(Origin::Landed);
                    commits.push(commit);
                }
            }
        }
    }
    let mut changes = Vec::with_capacity(commits.len());
    for (origin, files) in origins.iter().zip(git.tree_changes(&commits)?) {
        for file in files {
            leash.ensure()?;
            let place = Stamp::find(root, &file.path);
            let author = author(&place, windows);
            if *origin == Origin::Own
                && matches!(author, Author::Nobody)
                && place.changed_at.is_some_and(is_recent)
            {
                if fence.may_postpone {
                    return Ok(None);
                }
                found.contested = true;
            }
            changes.push((*origin, file, author));
        }
    }
    for (origin, (_, commit)) in origins.iter().zip(commits) {
        if *origin != Origin::Foreign {
            counted.insert(commit);
        }
    }
    while counted.len() > MAXIMUM_REMEMBERED {
        counted.shift_remove_index(0);
    }

    let held = || moves.steps.iter().filter(|step| is_held(step));
    let is_switched = held().any(|step| step.kind == MoveKind::Switched);
    let is_own = held().all(|step| step.kind == MoveKind::Own);
    let mut budget = Budget::default();
    let mut old = checkouts
        .shift_remove(root)
        .filter(|checkout| checkout.identity == identity)
        .map(|checkout| checkout.dirty)
        .unwrap_or_default();
    let mut committed = HashSet::new();
    let mut landed: HashMap<String, Content> = HashMap::new();
    for (origin, file, author) in changes {
        if origin == Origin::Foreign {
            if old.contains_key(&file.path) {
                let content = objects.blob(file.after.as_deref(), &mut budget)?;
                old.insert(file.path, Seen::unstamped(content));
            }
            continue;
        }
        if matches!(author, Author::Nobody) {
            continue;
        }
        let after = objects.blob(file.after.as_deref(), &mut budget)?;
        let mut base = || objects.blob(file.before.as_deref(), &mut budget);
        if origin == Origin::Own {
            let before = match old.get(&file.path) {
                Some(seen) => seen.content.clone(),
                None => base()?,
            };
            if found.settle(root, &file.path, &author, before, after.clone()) {
                committed.insert(file.path.clone());
                old.insert(file.path, Seen::unstamped(after));
            }
            continue;
        }
        let Some((_, worktree)) = &gone else { continue };
        let left = checkouts.get(worktree);
        let mut place = if left.is_some() {
            worktree.as_path()
        } else {
            root
        };
        let known = landed.get(&file.path).or_else(|| {
            left.and_then(|checkout| checkout.dirty.get(&file.path))
                .map(|seen| &seen.content)
        });
        let before = match known {
            Some(content) => content.clone(),
            None => {
                let base = base()?;
                match store.recorded_from(&worktree.to_string_lossy(), &file.path)? {
                    None => base,
                    Some((_, end)) if end.is(&after) => continue,
                    Some((start, end)) if start.is(&base) => {
                        place = worktree;
                        store.content(end)?.unwrap_or(base)
                    }
                    Some(_) => {
                        found.contested = true;
                        continue;
                    }
                }
            }
        };
        if found.settle(place, &file.path, &author, before, after.clone()) {
            landed.insert(file.path, after);
        }
    }

    let is_merging = UNFINISHED_MERGE
        .iter()
        .any(|name| std::fs::symlink_metadata(git_directory.join(name)).is_ok());
    let mut dirty = Vec::with_capacity(status.files.len());
    for (path, state) in &status.files {
        leash.ensure()?;
        let place = Stamp::find(root, path);
        let author = author(&place, windows);
        dirty.push((path, state, place, author));
    }
    dirty.sort_by_key(|(.., author)| matches!(author, Author::Nobody));
    let mut now = HashMap::with_capacity(dirty.len());
    for (path, state, place, author) in dirty {
        leash.ensure()?;
        let known = old.get(path);
        let mut baseline = || {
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
            Ok::<_, anyhow::Error>(match recorded {
                Some((start, end)) if start.is(&base) => store.content(end)?.unwrap_or(base),
                _ => base,
            })
        };
        let is_changing = match author {
            Author::Nobody => place.changed_at.is_some_and(is_recent),
            Author::Contested | Author::Window(_) => false,
        };
        if is_changing {
            match known {
                Some(seen) => {
                    now.insert(path.clone(), seen.clone());
                }
                None if is_new => {
                    now.insert(path.clone(), Seen::unstamped(baseline()?));
                }
                None => {}
            }
            continue;
        }
        let is_theirs =
            (is_merging && (state.unmerged || !state.unstaged)) || (is_switched && known.is_some());
        let before = match known {
            Some(seen) => Some(seen.content.clone()),
            None if is_theirs || matches!(author, Author::Nobody) => None,
            None => Some(baseline()?),
        };
        let content = match known {
            Some(seen)
                if seen.stamp.is_some()
                    && seen.stamp == place.stamp
                    && !matches!(seen.content, Content::Unread(_)) =>
            {
                seen.content.clone()
            }
            _ => {
                let read = Content::read(&root.join(path), place.stamp, &mut budget);
                let is_claimed = match author {
                    Author::Nobody => false,
                    Author::Contested => true,
                    Author::Window(window) => window.end.is_some(),
                };
                if !read.is_steady && !is_claimed {
                    now.extend(known.map(|seen| (path.clone(), seen.clone())));
                    continue;
                }
                read.content
            }
        };
        if let Some(before) = before.filter(|_| !is_theirs) {
            found.settle(root, path, &author, before, content.clone());
        }
        let stamp = place.stamp;
        now.insert(path.clone(), Seen { stamp, content });
    }

    if !is_merging {
        for (path, seen) in &old {
            if status.files.contains_key(path) || committed.contains(path) {
                continue;
            }
            leash.ensure()?;
            let place = Stamp::find(root, path);
            let author = author(&place, windows);
            if matches!(author, Author::Nobody) {
                if place.changed_at.is_some_and(is_recent) {
                    now.insert(path.clone(), seen.clone());
                }
                continue;
            }
            let content = Content::read(&root.join(path), place.stamp, &mut budget).content;
            let is_undone = is_own
                || store
                    .recorded_from(&root.to_string_lossy(), path)?
                    .is_some_and(|(start, _)| start.is(&content));
            if is_undone {
                found.settle(root, path, &author, seen.content.clone(), content);
            }
        }
    }
    let checkout = Checkout {
        identity,
        head: moves.latest.or(status.head),
        moves_read: Some(moves.end),
        dirty: now,
    };
    checkouts.insert(root.to_owned(), checkout);
    Ok(Some(found))
}

struct Moves {
    steps: Vec<Move>,
    latest: Option<String>,
    end: u64,
}

fn read_moves(git_directory: &Path, position: Option<u64>, since: Moment) -> Result<Moves> {
    use std::io::{Read, Seek, SeekFrom};

    let mut moves = Moves {
        steps: Vec::new(),
        latest: None,
        end: 0,
    };
    let mut file = match std::fs::File::open(git_directory.join("logs/HEAD")) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(moves),
        Err(error) => return Err(error).context("could not read where HEAD has been"),
    };
    moves.end = file.metadata()?.len();
    let known = position.filter(|position| *position <= moves.end);
    let mut offset = known.unwrap_or_else(|| moves.end.saturating_sub(MAXIMUM_MOVES_BYTES));
    ensure!(
        moves.end - offset <= MAXIMUM_MOVES_BYTES,
        "HEAD moved too often"
    );
    file.seek(SeekFrom::Start(offset))?;
    let mut bytes = Vec::new();
    file.take(moves.end - offset).read_to_end(&mut bytes)?;
    let earliest = match known {
        Some(_) => i64::MIN,
        None => i64::try_from(since.div_euclid(NANOSECONDS)).unwrap_or(i64::MAX),
    };
    for line in bytes.split_inclusive(|byte| *byte == b'\n') {
        if let Some(step) = parse_move(&String::from_utf8_lossy(line), offset) {
            moves.latest = Some(step.after.clone());
            if step.at >= earliest && step.before.as_ref() != Some(&step.after) {
                moves.steps.push(step);
            }
        }
        offset += line.len() as u64;
    }
    Ok(moves)
}

fn parse_move(line: &str, offset: u64) -> Option<Move> {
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
    Some(Move {
        at: by.rsplit(' ').nth(1)?.parse().ok()?,
        offset,
        before: object(before),
        after: after.to_owned(),
        kind,
    })
}
