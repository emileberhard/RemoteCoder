use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

use tokio::sync::{mpsc, oneshot};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::book::{ANNOUNCEMENT_DELAY, Ancestor, Book, Checked, Ended, Fence, Moment, Work};
use super::content::Stamp;
use super::git::Leash;
use super::owner::{Event, Owner, Surroundings};
use super::shared::Source;
use super::store::{Review, Store, TurnEdits};
use crate::turns::TurnKey;

const PRELUDE: &str = r#"
ed() { sed "s/^$2\$/$3/" "$1" > "$1.new"; cat "$1.new" > "$1"; rm "$1.new"; }
"#;

type Counts = BTreeMap<String, (u64, u64)>;

struct World {
    _directory: tempfile::TempDir,
    top: PathBuf,
    main: PathBuf,
    mine: PathBuf,
    book: Book,
    ancestors: Vec<Ancestor>,
    items: usize,
}

#[derive(Default)]
struct Run<'a> {
    folder: Option<&'a Path>,
    chat: Option<&'a str>,
    turn: Option<&'a str>,
    unchecked: bool,
    late: bool,
}

fn now() -> Moment {
    let elapsed = SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .unwrap();
    i128::try_from(elapsed.as_nanos()).unwrap()
}

fn work(folder: &Path, command: &str) -> Work {
    Work {
        folder: Some(folder.to_owned()),
        command: command.to_owned(),
        files: Vec::new(),
    }
}

fn ended(work: Work, started_at: Option<Moment>) -> Ended {
    Ended {
        work,
        ancestors: Vec::new(),
        background: None,
        started_at,
        at: now(),
    }
}

fn shell(folder: &Path, command: &str) {
    let mut shell = std::process::Command::new("/bin/sh");
    shell.args(["-c", &format!("{PRELUDE}{command}")]);
    for (name, value) in [
        ("GIT_CONFIG_GLOBAL", "/dev/null"),
        ("GIT_CONFIG_NOSYSTEM", "1"),
        ("GIT_AUTHOR_NAME", "Tests"),
        ("GIT_AUTHOR_EMAIL", "tests@example.invalid"),
        ("GIT_COMMITTER_NAME", "Tests"),
        ("GIT_COMMITTER_EMAIL", "tests@example.invalid"),
        ("GIT_EDITOR", "true"),
    ] {
        shell.env(name, value);
    }
    let output = shell.current_dir(folder).output().unwrap();
    assert!(output.status.code().is_some());
}

impl World {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let top = std::fs::canonicalize(directory.path()).unwrap();
        let main = top.join("main");
        std::fs::create_dir(&main).unwrap();
        shell(
            &main,
            "git init -qb main; for i in 1 2 3 4 5 6; do seq 40 > f$i.py; done
             git add -A; git commit -qm base
             git switch -qc theirs; for i in 1 2 3; do ed f$i.py 2 theirs; done; seq 9 > new.py; git add -A
             GIT_AUTHOR_DATE=2026-12-01T10:00:00 git commit -qm theirs; git switch -q main
             git worktree add -qb mine ../mine; git worktree add -qb main2 ../up theirs",
        );
        let store = Store::open(&top.join("state")).unwrap();
        let mut world = Self {
            book: Book::new(store, top.join("home")),
            mine: top.join("mine"),
            main,
            top,
            _directory: directory,
            ancestors: Vec::new(),
            items: 0,
        };
        for chat in ["A", "B"] {
            world.begin(chat, "1");
        }
        world.pass(now());
        world
    }

    fn pass(&self, moment: Moment) {
        let probe = self.top.join("probe");
        loop {
            std::fs::write(&probe, "").unwrap();
            let _ =
                std::fs::set_permissions(&probe, std::fs::metadata(&probe).unwrap().permissions());
            if Stamp::of(&probe).unwrap().changed_at > moment {
                return;
            }
        }
    }

    fn begin(&mut self, chat: &str, turn: &str) {
        let folder = Some(self.mine.clone());
        let due = self
            .book
            .begin_turn(&TurnKey::new(chat, turn), folder, now());
        self.check(due);
    }

    fn check(&mut self, due: impl IntoIterator<Item = PathBuf>) {
        let fence = Fence {
            settled_before: Moment::MAX,
            may_postpone: false,
        };
        for root in due {
            self.book.check(&root, fence, &Leash::default()).unwrap();
        }
    }

    fn check_early(&mut self, settled_before: Moment, may_postpone: bool) -> Checked {
        let fence = Fence {
            settled_before,
            may_postpone,
        };
        let root = self.mine.clone();
        self.book.check(&root, fence, &Leash::default()).unwrap()
    }

    fn end(&mut self, chat: &str, turn: &str, item: &str, background: Option<&str>) -> Moment {
        let mut ended = ended(Work::default(), None);
        ended.background = background.map(str::to_owned);
        let at = ended.at;
        let turn = TurnKey::new(chat, turn);
        let due = self.book.end_work(&turn, item, ended).unwrap().due;
        self.check(due);
        at
    }

    fn start(
        &mut self,
        chat: &str,
        turn: &str,
        folder: &Path,
        command: &str,
        late: bool,
    ) -> String {
        let turn = TurnKey::new(chat, turn);
        self.items += 1;
        let item = format!("item-{}", self.items);
        let begun = now();
        let due = self
            .book
            .begin_work(
                &turn,
                &item,
                work(folder, command),
                &self.ancestors,
                begun + ANNOUNCEMENT_DELAY,
            )
            .unwrap()
            .due;
        if !late {
            self.check(due);
        }
        self.pass(begun);
        item
    }

    fn act(&mut self, command: &str, run: Run<'_>) {
        let folder = run.folder.unwrap_or(&self.mine).to_owned();
        let (chat, turn) = (run.chat.unwrap_or("A"), run.turn.unwrap_or("1"));
        if self.book.current(chat).0 != TurnKey::new(chat, turn) {
            self.begin(chat, turn);
        }
        let item = self.start(chat, turn, &folder, command, run.late);
        shell(if folder.exists() { &folder } else { &self.top }, command);
        let end = if run.unchecked {
            let ended = ended(Work::default(), None);
            let at = ended.at;
            let turn = TurnKey::new(chat, turn);
            self.book.end_work(&turn, &item, ended).unwrap();
            at
        } else {
            self.end(chat, turn, &item, None)
        };
        self.pass(end);
    }

    fn run(&mut self, command: &str) {
        self.act(command, Run::default());
    }

    fn outside(&self, command: &str) {
        shell(&self.mine, command);
        self.pass(now());
    }

    fn end_turn(&mut self) {
        let ended = self.book.end_turn(&TurnKey::new("A", "1"), now());
        let due = ended.unwrap().due;
        self.check(due);
        self.check([self.mine.clone()]);
    }

    fn review(&mut self, chat: &str, turn: Option<&str>) -> Review {
        self.book.store.review(chat, turn).unwrap()
    }

    fn counts(&mut self, chat: &str, turn: Option<&str>) -> Counts {
        let mut counts = Counts::new();
        for reviewed in self.review(chat, turn).files {
            let lines = reviewed.file.lines.expect("counted lines");
            let total = counts.entry(reviewed.file.path).or_default();
            total.0 += lines.additions;
            total.1 += lines.deletions;
        }
        counts
    }
}

struct Case {
    name: &'static str,
    chat: &'static str,
    turn: Option<&'static str>,
    expected: &'static [(&'static str, u64, u64)],
    act: fn(&mut World),
}

const fn case(
    name: &'static str,
    expected: &'static [(&'static str, u64, u64)],
    act: fn(&mut World),
) -> Case {
    Case {
        name,
        chat: "A",
        turn: None,
        expected,
        act,
    }
}

fn check_cases(cases: Vec<Case>) {
    let next = Mutex::new(cases.into_iter());
    let failures = Mutex::new(Vec::new());
    std::thread::scope(|scope| {
        for _ in 0..8 {
            scope.spawn(|| {
                loop {
                    let Some(case) = next.lock().unwrap().next() else {
                        return;
                    };
                    let mut world = World::new();
                    (case.act)(&mut world);
                    let expected: Counts = case
                        .expected
                        .iter()
                        .map(|(path, added, removed)| ((*path).to_owned(), (*added, *removed)))
                        .collect();
                    let found = world.counts(case.chat, case.turn);
                    if found != expected {
                        failures.lock().unwrap().push(format!(
                            "{}: found {found:?}, expected {expected:?}",
                            case.name
                        ));
                    }
                }
            });
        }
    });
    let failures = failures.into_inner().unwrap();
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

fn in_own_process(name: &str, test: fn()) {
    const MARKER: &str = "RC_TEST_IN_OWN_PROCESS";
    if std::env::var_os(MARKER).is_some() {
        return test();
    }
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", &format!("edits::tests::{name}")])
        .env(MARKER, "1")
        .output()
        .unwrap();
    let printed = String::from_utf8_lossy(&output.stdout);
    assert!(output.status.success(), "{printed}");
    assert!(printed.contains("1 passed"), "{printed}");
}

const LAND: &str =
    "cd ../main; git merge -q --ff-only mine; git worktree remove ../mine; git branch -d mine";

#[test]
fn a_chat_is_credited_with_exactly_what_its_own_commands_changed() {
    in_own_process(
        "a_chat_is_credited_with_exactly_what_its_own_commands_changed",
        check_git_cases,
    );
}

fn check_git_cases() {
    check_cases(vec![
        case("plain edit", &[("f1.py", 1, 1)], |w| w.run("ed f1.py 5 x")),
        case(
            "conflicting merge, then resolved",
            &[("f1.py", 1, 1), ("f4.py", 1, 1)],
            |w| {
                w.run("ed f1.py 2 mine; git commit -qam m");
                w.run("git merge theirs");
                w.run("sed '/^<<<*/d;/^===*/d;/^>>>*/d;/^theirs/d' f1.py > n; cat n > f1.py; rm n; git add f1.py");
                w.run("ed f4.py 5 x");
                w.run("git add -A; git commit -qm merged");
            },
        ),
        case(
            "conflicting merge, resolved and committed in one command",
            &[("f1.py", 1, 1)],
            |w| {
                w.run("ed f1.py 2 mine; git commit -qam m");
                w.run("git merge theirs");
                w.run("git checkout --theirs f1.py; git add -A; git commit -qm merged");
            },
        ),
        case("merge without commit", &[], |w| {
            w.run("git merge --no-ff --no-commit theirs");
            w.run("ls");
            w.run("git commit -qm merged");
        }),
        case("squash merge", &[], |w| {
            w.run("git merge --squash theirs");
            w.run("git commit -qm squashed");
        }),
        case(
            "edit, switch branch, switch back",
            &[("f5.py", 1, 1)],
            |w| {
                w.run("ed f5.py 5 x; git commit -qam e");
                w.run("git switch -qc other theirs");
                w.run("git switch -q mine");
            },
        ),
        case(
            "uncommitted edit carried to another branch",
            &[("f5.py", 1, 1)],
            |w| {
                w.run("ed f5.py 5 x");
                w.run("git switch -qc other theirs");
            },
        ),
        case("stash", &[], |w| {
            w.run("ed f5.py 5 x");
            w.run("git stash -q");
        }),
        case("stash and pop", &[("f5.py", 1, 1)], |w| {
            w.run("ed f5.py 5 x");
            w.run("git stash -q");
            w.run("git stash pop");
        }),
        case(
            "commit, then rebase on others",
            &[("f1.py", 1, 1), ("f5.py", 1, 1)],
            |w| {
                w.run("ed f5.py 5 x; ed f1.py 30 y; git commit -qam e");
                w.run("git rebase theirs");
            },
        ),
        case(
            "commit and rebase in one command",
            &[("f1.py", 1, 1), ("f5.py", 1, 1)],
            |w| {
                w.run("ed f5.py 5 x; ed f1.py 30 y");
                w.run("git commit -qam e; git rebase theirs");
            },
        ),
        case(
            "edit, commit, rebase in one command",
            &[("f1.py", 1, 1), ("f5.py", 1, 1)],
            |w| {
                w.run("ed f5.py 5 x; ed f1.py 30 y; git commit -qam e; git rebase theirs");
            },
        ),
        case("cherry-pick of theirs", &[], |w| {
            w.run("git cherry-pick theirs")
        }),
        case(
            "cherry-pick of theirs after a conflict",
            &[("f1.py", 1, 1)],
            |w| {
                w.run("ed f1.py 2 mine; git commit -qam m");
                w.run("git cherry-pick theirs");
                w.run("git checkout --theirs f1.py; git add -A; git -c core.editor=true cherry-pick --continue");
            },
        ),
        case("throw away with reset --hard", &[], |w| {
            w.run("ed f5.py 5 x");
            w.run("git reset -q --hard");
        }),
        case("reset --soft an own commit", &[("f5.py", 1, 1)], |w| {
            w.run("ed f5.py 5 x; git commit -qam e");
            w.run("git reset -q --soft HEAD~1");
        }),
        case(
            "edit and amend in one command",
            &[("f5.py", 1, 1), ("f6.py", 1, 1)],
            |w| {
                w.run("ed f5.py 5 x; git commit -qam e");
                w.run("ed f6.py 5 x; git commit -qa --amend --no-edit");
            },
        ),
        case("pull and edit in one command", &[("f1.py", 1, 1)], |w| {
            w.run("git merge -q --ff-only theirs; ed f1.py 5 x");
        }),
        case(
            "commit, then edit again, one command",
            &[("f1.py", 2, 2)],
            |w| {
                w.run("ed f1.py 5 x; git commit -qam e; ed f1.py 9 y");
            },
        ),
        case(
            "two commands before one check",
            &[("f1.py", 1, 1), ("f2.py", 1, 1)],
            |w| {
                w.act(
                    "ed f1.py 5 x",
                    Run {
                        unchecked: true,
                        ..Run::default()
                    },
                );
                w.run("ed f2.py 5 x");
            },
        ),
        case("revert own commit", &[], |w| {
            w.run("ed f1.py 5 x; git commit -qam e");
            w.run("git revert --no-edit HEAD");
        }),
        case(
            "person commits between two agent commands",
            &[("f1.py", 1, 1)],
            |w| {
                w.run("ed f1.py 5 x");
                w.outside("ed f2.py 9 p; GIT_COMMITTER_DATE=2026-12-01T10:00:00 git commit -qam p");
                w.run("ls");
            },
        ),
        case("fast-forward beside a path that never was", &[], |w| {
            w.run("ls ../never/here; git merge -q --ff-only theirs");
        }),
        case("fast-forward beside a new worktree", &[], |w| {
            let mine = w.mine.clone();
            let command = "git worktree add -q --detach ../audit; ls ../never/here
                 git merge -q --ff-only main2";
            let item = w.start("A", "1", &mine, command, false);
            w.outside("cd ../up; ed f4.py 9 z; git commit -qam z");
            shell(&mine, command);
            w.end("A", "1", &item, None);
        }),
        case(
            "a pull request squashed elsewhere",
            &[("f1.py", 1, 1)],
            |w| {
                let run = Run {
                    unchecked: true,
                    ..Run::default()
                };
                w.act(": gh pr merge 1 --squash", run);
                w.run("ed f1.py 5 x");
            },
        ),
        case(
            "a command named only when it ends",
            &[("f1.py", 1, 1)],
            |w| {
                let mine = w.mine.clone();
                let command = "cd ../main; ed f1.py 5 x";
                let item = w.start("A", "1", &mine, "Edit a file", false);
                shell(&mine, command);
                let turn = TurnKey::new("A", "1");
                let done = ended(work(&mine, command), None);
                let due = w.book.end_work(&turn, &item, done).unwrap().due;
                w.check(due);
            },
        ),
        case(
            "a folder replaced by a link to another",
            &[("d/a.py", 0, 3), ("d", 1, 0)],
            |w| {
                w.outside(
                    "mkdir d e; seq 3 > d/a.py; seq 3 > e/a.py; git add -A; git commit -qm d",
                );
                w.run("ls");
                w.run("rm -r d; ln -s e d");
            },
        ),
        case(
            "leftovers and a colleague branch",
            &[("f6.py", 1, 1)],
            |w| {
                w.outside("seq 99 > left.py; ed f3.py 9 old");
                w.run("git log -p theirs; ls");
                w.run("ed f6.py 5 x");
            },
        ),
        case(
            "own edit on an already dirty file",
            &[("f3.py", 1, 1)],
            |w| {
                w.outside("ed f3.py 9 old");
                w.run("ls");
                w.run("ed f3.py 12 x");
            },
        ),
        case("commit leftovers made by someone else", &[], |w| {
            w.outside("ed f3.py 9 old");
            w.run("git commit -qam theirs");
        }),
        case(
            "whole chat skips what a pull changed",
            &[("f1.py", 2, 2)],
            |w| {
                w.run("ed f1.py 5 x; git commit -qam e");
                w.act(
                    "git merge theirs --no-edit",
                    Run {
                        turn: Some("2"),
                        ..Run::default()
                    },
                );
                w.act(
                    "ed f1.py 30 y",
                    Run {
                        turn: Some("3"),
                        ..Run::default()
                    },
                );
            },
        ),
        Case {
            turn: Some("2"),
            ..case("this turn only", &[("f1.py", 1, 1)], |w| {
                w.run("ed f1.py 5 x; ed f2.py 5 x");
                w.act(
                    "ed f1.py 30 y",
                    Run {
                        turn: Some("2"),
                        ..Run::default()
                    },
                );
            })
        },
        case("formatter in a commit hook", &[("f1.py", 2, 1)], |w| {
            w.outside("H=../main/.git/hooks; mkdir -p $H; printf '#!/bin/sh\\necho fmt >> f1.py; git add f1.py\\n' > $H/pre-commit; chmod +x $H/pre-commit");
            w.run("ed f1.py 5 x");
            w.run("git commit -qam e");
        }),
        case("two chats, different files", &[("f1.py", 1, 1)], |w| {
            w.act(
                "ed f2.py 5 b",
                Run {
                    chat: Some("B"),
                    ..Run::default()
                },
            );
            w.run("ed f1.py 5 x");
        }),
        case(
            "background write after the command returned",
            &[("f1.py", 1, 1)],
            |w| {
                let mine = w.mine.clone();
                let item = w.start("A", "1", &mine, "job", false);
                w.end("A", "1", &item, Some("task"));
                w.book
                    .background("A", HashSet::from(["task".into()]), false, now())
                    .unwrap();
                w.run("ls");
                w.outside("ed f1.py 5 x");
                let ended = w.book.background("A", HashSet::new(), false, now());
                let due = ended.unwrap().due;
                w.check(due);
            },
        ),
        Case {
            chat: "B",
            ..case("own background job, other chat edits", &[], |w| {
                let mine = w.mine.clone();
                let item = w.start("A", "1", &mine, "job", false);
                w.end("A", "1", &item, Some("task"));
                w.act(
                    "ed f1.py 5 x",
                    Run {
                        chat: Some("B"),
                        ..Run::default()
                    },
                );
            })
        },
        case(
            "edit in worktree, then commit, merge, remove",
            &[("f1.py", 1, 1)],
            |w| {
                w.run("ed f1.py 5 x");
                w.run(&format!("git commit -qam e; {LAND}"));
            },
        ),
        case(
            "edit, commit, merge, remove in one command",
            &[("f1.py", 1, 1)],
            |w| {
                w.run(&format!("ed f1.py 5 x; git commit -qam e; {LAND}"));
            },
        ),
        case(
            "new worktree, edit, commit, merge, remove in one command",
            &[("f1.py", 1, 1)],
            |w| {
                let main = w.main.clone();
                w.act(
                "git worktree add -qb q ../q; cd ../q; ed f1.py 5 x; git commit -qam e; cd ../main; git merge -q --ff-only q; git worktree remove ../q",
                Run { folder: Some(&main), ..Run::default() },
            );
            },
        ),
        case(
            "same change seen from two checkouts",
            &[("f1.py", 1, 1)],
            |w| {
                let main = w.main.clone();
                w.run("ed f1.py 5 x; git commit -qam e");
                w.act(
                    "git merge -q --ff-only mine",
                    Run {
                        folder: Some(&main),
                        ..Run::default()
                    },
                );
            },
        ),
        case(
            "two chats, same file, different moments",
            &[("f1.py", 1, 1)],
            |w| {
                w.run("ed f1.py 5 x");
                w.act(
                    "ed f1.py 30 b",
                    Run {
                        chat: Some("B"),
                        ..Run::default()
                    },
                );
            },
        ),
        case(
            "rename a file",
            &[("f1.py", 0, 40), ("g1.py", 40, 0)],
            |w| w.run("git mv f1.py g1.py"),
        ),
        case("delete a file, commit later", &[("f1.py", 0, 40)], |w| {
            w.run("rm f1.py");
            w.run("git commit -qam d");
        }),
        case("first command edits and commits", &[("f1.py", 1, 1)], |w| {
            w.run("ed f1.py 5 x; git add -A; git commit -qm e; git push -q . HEAD:pub");
        }),
        case("checkout -- throws the edit away", &[], |w| {
            w.run("ed f1.py 5 x");
            w.run("git checkout -- f1.py");
        }),
        case(
            "person edits between two agent commands",
            &[("f1.py", 2, 2)],
            |w| {
                w.run("ed f1.py 5 x");
                w.outside("ed f2.py 9 p");
                w.run("ed f1.py 7 y");
            },
        ),
        case(
            "two commits, merge, remove in one command",
            &[("f1.py", 2, 2)],
            |w| {
                w.run(&format!(
                    "ed f1.py 5 x; git commit -qam e; ed f1.py 9 y; git commit -qam e2; {LAND}"
                ));
            },
        ),
        case(
            "merges a branch while another chat commits to it",
            &[],
            |w| {
                let main = w.main.clone();
                let item = w.start("A", "1", &main, "git merge", false);
                w.act(
                    "ed f1.py 5 x; git commit -qam e",
                    Run {
                        chat: Some("B"),
                        ..Run::default()
                    },
                );
                shell(&main, "git merge -q --ff-only mine");
                w.end("A", "1", &item, None);
            },
        ),
        Case {
            chat: "B",
            ..case("two chats, same file, one check", &[], |w| {
                w.act(
                    "ed f1.py 5 x",
                    Run {
                        unchecked: true,
                        ..Run::default()
                    },
                );
                w.act(
                    "ed f1.py 9 y",
                    Run {
                        chat: Some("B"),
                        ..Run::default()
                    },
                );
            })
        },
        case("a person deletes a file, agent runs git status", &[], |w| {
            w.run("ls");
            w.outside("rm f1.py");
            w.run("git status");
        }),
        case("agent deletes a whole folder", &[("d/a.py", 0, 3)], |w| {
            w.outside("mkdir d; seq 3 > d/a.py; git add -A; git commit -qm d");
            w.run("ls");
            w.run("rm -r d");
        }),
        case(
            "recorded edit, then edit, commit, merge, remove in one command",
            &[("f1.py", 2, 2)],
            |w| {
                w.run("ed f1.py 5 x");
                w.run(&format!("ed f1.py 9 y; git commit -qam e; {LAND}"));
            },
        ),
        Case {
            turn: Some("2"),
            ..case(
                "turn ends before the next check is due",
                &[("f1.py", 1, 1)],
                |w| {
                    w.act(
                        "ed f1.py 5 x",
                        Run {
                            unchecked: true,
                            ..Run::default()
                        },
                    );
                    w.end_turn();
                    w.act(
                        "ed f1.py 9 y",
                        Run {
                            turn: Some("2"),
                            ..Run::default()
                        },
                    );
                },
            )
        },
        case(
            "delete one file, edit its neighbour",
            &[("f1.py", 0, 40), ("f2.py", 1, 1)],
            |w| {
                w.run("ls");
                w.run("rm f1.py; ed f2.py 5 x");
            },
        ),
        case(
            "new worktree and first edit in one command",
            &[("f2.py", 1, 1)],
            |w| {
                let main = w.main.clone();
                w.act(
                    "git worktree add -qb q ../q && cd ../q && ed f2.py 5 x",
                    Run {
                        folder: Some(&main),
                        ..Run::default()
                    },
                );
            },
        ),
        case(
            "stash, fast-forward, pop in one command",
            &[("f1.py", 1, 1)],
            |w| {
                w.run("ed f1.py 30 x");
                w.run("git stash -q; git merge -q --ff-only theirs; git stash pop");
            },
        ),
        case("restore, then fast-forward in one command", &[], |w| {
            w.run("ed f5.py 5 x");
            w.run("git restore f5.py; git merge -q --ff-only theirs");
        }),
        case("symlink to a long file", &[("l.py", 1, 0)], |w| {
            w.run("ln -s f1.py l.py")
        }),
        case(
            "leftover staged file in a removed worktree",
            &[("f1.py", 1, 1)],
            |w| {
                w.outside("ed f3.py 9 old; git add -A");
                w.run("ls");
                w.run(&format!("ed f1.py 5 x; git commit -qam e; {LAND}"));
            },
        ),
        case("opposite edits in two worktrees", &[("f1.py", 2, 2)], |w| {
            let up = w.top.join("up");
            w.outside("cd ../up; ed f1.py 5 x; git commit -qam u");
            w.run("ed f1.py 5 x");
            w.act(
                "ed f1.py x 5",
                Run {
                    folder: Some(&up),
                    ..Run::default()
                },
            );
        }),
        case(
            "first command in a checkout is over before its first check",
            &[("f1.py", 1, 1), ("f2.py", 1, 1)],
            |w| {
                let up = w.top.join("up");
                w.act(
                    "ed f1.py 5 x; git commit -qam e; ed f2.py 5 x",
                    Run {
                        folder: Some(&up),
                        late: true,
                        ..Run::default()
                    },
                );
            },
        ),
    ]);
}

#[test]
fn a_change_two_unrelated_chats_could_have_made_leaves_both_incomplete() {
    let mut world = World::new();
    world.act(
        "ed f1.py 5 x",
        Run {
            unchecked: true,
            ..Run::default()
        },
    );
    world.act(
        "ed f1.py 9 y",
        Run {
            chat: Some("B"),
            ..Run::default()
        },
    );
    for chat in ["A", "B"] {
        let edits = world
            .book
            .store
            .publish(&TurnKey::new(chat, "1"))
            .unwrap()
            .unwrap();
        assert!(!edits.complete && edits.files.is_empty());
    }
}

#[test]
fn copied_commits_leave_the_turn_incomplete() {
    for (first, command) in [
        ("ls", "git merge --squash theirs; git commit -qm squashed"),
        ("ls", "git cherry-pick -n theirs"),
        ("git cherry-pick -n theirs", "ed f1.py 30 x"),
    ] {
        let mut world = World::new();
        let run = Run {
            unchecked: true,
            ..Run::default()
        };
        world.act(first, run);
        world.run(command);
        let store = &mut world.book.store;
        let edits = store.publish(&TurnKey::new("A", "1")).unwrap().unwrap();
        assert!(!edits.complete && edits.files.is_empty(), "{command}");
    }
}

#[test]
fn a_restarted_gateway_continues_an_unfinished_edit() {
    let mut world = World::new();
    world.run("ed f1.py 5 x");
    let store = Store::open(&world.top.join("state")).unwrap();
    world.book = Book::new(store, world.top.join("home"));
    world.act(
        "ed f1.py 9 y",
        Run {
            late: true,
            ..Run::default()
        },
    );
    assert_eq!(
        world.counts("A", None),
        Counts::from([("f1.py".into(), (2, 2))])
    );
}

#[test]
fn an_agents_edits_count_in_every_ancestor_that_is_running() {
    let mut world = World::new();
    let child = TurnKey::new("child", "c1");
    let folder = Some(world.mine.clone());
    let due = world.book.begin_turn(&child, folder, now());
    world.check(due);
    world.ancestors = ["B", "A"].map(ancestor).into();
    world.book.end_turn(&TurnKey::new("B", "1"), now()).unwrap();
    world.act(
        "ed f1.py 5 x",
        Run {
            chat: Some("child"),
            turn: Some("c1"),
            ..Run::default()
        },
    );
    let edited = Counts::from([("f1.py".into(), (1, 1))]);
    assert_eq!(world.counts("child", Some("c1")), edited);
    assert_eq!(world.counts("A", Some("1")), edited);
    assert_eq!(world.counts("B", None), edited);
    assert_eq!(world.counts("B", Some("1")), Counts::new());
}

#[test]
fn a_command_announced_again_counts_where_it_starts() {
    let mut world = World::new();
    let main = world.main.clone();
    let item = world.start("A", "1", &main, "ed f1.py 5 x", false);
    let again = work(&world.mine, "ed f1.py 5 x");
    let turn = TurnKey::new("A", "1");
    let begun = world.book.begin_work(&turn, &item, again, &[], now());
    world.check(begun.unwrap().due);
    shell(&world.mine, "ed f1.py 5 x");
    world.end("A", "1", &item, None);
    assert_eq!(
        world.counts("A", Some("1")),
        Counts::from([("f1.py".into(), (1, 1))])
    );
}

#[test]
fn a_subagents_command_counts_in_the_turn_it_ran_in() {
    let mut world = World::new();
    let turn = TurnKey::new("A", "1");
    let work_as_agent = |world: &mut World, item: &str, command: &str| {
        let begun = now();
        world.pass(begun);
        shell(&world.mine, command);
        let done = ended(work(&world.mine, command), Some(begun));
        let due = world.book.end_agent_work("A", item, done).unwrap().due;
        world.check(due);
        world.pass(now());
    };
    work_as_agent(&mut world, "during", "ed f1.py 5 x");
    world.end_turn();
    work_as_agent(&mut world, "between", "ed f2.py 5 x");
    let edited = |paths: &[&str]| -> Counts {
        paths
            .iter()
            .map(|path| ((*path).to_owned(), (1, 1)))
            .collect()
    };
    assert_eq!(world.counts("A", Some("1")), edited(&["f1.py"]));
    assert_eq!(world.counts("A", None), edited(&["f1.py", "f2.py"]));
    assert!(world.book.store.publish(&turn).unwrap().unwrap().complete);
}

#[test]
fn a_command_in_an_unknown_folder_leaves_its_turn_incomplete() {
    for is_agent in [false, true] {
        let mut world = World::new();
        let turn = TurnKey::new("A", "1");
        let unplaced = || Work {
            command: "make".to_owned(),
            ..Work::default()
        };
        let done = ended(unplaced(), Some(now()));
        let outcome = if is_agent {
            world.book.end_agent_work("A", "command", done)
        } else {
            let begun = world
                .book
                .begin_work(&turn, "command", unplaced(), &[], now());
            begun.unwrap();
            world.book.end_work(&turn, "command", done)
        };
        assert_eq!(outcome.unwrap().touched, HashSet::from([turn.clone()]));
        assert!(!world.book.store.publish(&turn).unwrap().unwrap().complete);
    }
}

#[test]
fn an_agent_cut_off_during_its_work_leaves_its_turn_incomplete() {
    for (background, is_cut_off, complete) in [
        (None, false, true),
        (None, true, false),
        (Some("agent"), false, true),
        (Some("agent"), true, false),
    ] {
        let mut world = World::new();
        let turn = TurnKey::new("A", "1");
        let begun = world
            .book
            .begin_work(&turn, "call", Work::default(), &[], now());
        begun.unwrap();
        let running = HashSet::from(["agent".to_owned()]);
        world.book.background("A", running, false, now()).unwrap();
        if background.is_some() || !is_cut_off {
            world.end("A", "1", "call", background);
        }
        world.end_turn();
        let stopped = is_cut_off && background.is_some();
        let over = world
            .book
            .background("A", HashSet::new(), stopped, now())
            .unwrap();
        assert_eq!(!over.touched.is_empty(), stopped);
        let edits = world.book.store.publish(&turn).unwrap();
        assert_eq!(edits.is_none_or(|edits| edits.complete), complete);
    }
}

fn ancestor(thread: &str) -> Ancestor {
    Ancestor {
        thread: thread.to_owned(),
        running: None,
    }
}

#[test]
fn work_seen_only_when_it_ended_counts_from_its_proven_start() {
    let mut world = World::new();
    let turn = TurnKey::new("A", "1");
    let begun = now();
    world.pass(begun);
    shell(&world.mine, "ed f1.py 5 x");
    let done = || ended(work(&world.mine, "ed f1.py 5 x"), Some(begun));
    let (first, again) = (done(), done());
    let due = world.book.end_work(&turn, "missed", first).unwrap().due;
    world.check(due);
    let edited = Counts::from([("f1.py".into(), (1, 1))]);
    assert_eq!(world.counts("A", Some("1")), edited);

    let repeated = world.book.end_work(&turn, "missed", again).unwrap();
    assert!(repeated.due.is_empty() && repeated.touched.is_empty());
    let edits = world.book.store.publish(&turn).unwrap().unwrap();
    assert!(edits.complete);
}

#[test]
fn work_without_a_proven_start_leaves_its_turn_and_running_ancestors_incomplete() {
    let mut world = World::new();
    let child = TurnKey::new("child", "c1");
    world.begin("child", "c1");
    let mut unproven = ended(work(&world.mine, "ls"), None);
    unproven.ancestors = vec![ancestor("A")];
    let outcome = world.book.end_work(&child, "missed", unproven).unwrap();
    let marked = [child, TurnKey::new("A", "1")];
    assert_eq!(outcome.touched, HashSet::from(marked.clone()));
    for turn in marked {
        let edits = world.book.store.publish(&turn).unwrap().unwrap();
        assert!(!edits.complete && edits.files.is_empty());
    }
}

#[test]
fn a_change_nobody_has_claimed_yet_waits_for_the_command_that_made_it() {
    let mut world = World::new();
    world.run("ls");
    let begun = now();
    world.pass(begun);
    shell(&world.mine, "ed f1.py 5 x; git commit -qam e; ed f2.py 5 x");
    world.check_early(begun, true);
    world.check_early(begun, false);
    let done = ended(work(&world.mine, "job"), Some(begun));
    let turn = TurnKey::new("A", "1");
    let due = world.book.end_work(&turn, "job", done).unwrap().due;
    world.check(due);
    let edited = [("f1.py".into(), (1, 1)), ("f2.py".into(), (1, 1))];
    assert_eq!(world.counts("A", None), Counts::from(edited));
}

#[test]
fn a_command_known_only_after_its_change_was_passed_over_leaves_the_turn_incomplete() {
    let mut world = World::new();
    world.run("ls");
    let begun = now();
    world.pass(begun);
    shell(&world.mine, "ed f1.py 5 x");
    world.check([world.mine.clone()]);
    let done = ended(work(&world.mine, "job"), Some(begun));
    let turn = TurnKey::new("A", "1");
    let due = world.book.end_work(&turn, "job", done).unwrap().due;
    world.check(due);
    let edits = world.book.store.publish(&turn).unwrap().unwrap();
    assert!(!edits.complete && edits.files.is_empty());
}

#[test]
fn a_persons_change_is_looked_at_again_before_the_agent_edits_the_same_file() {
    let mut world = World::new();
    world.run("ls");
    let before = now();
    world.pass(before);
    world.outside("ed f1.py 5 p");
    let first = world.check_early(before, true);
    assert!(matches!(first, Checked::Done { again: true, .. }));
    let second = world.check_early(now(), false);
    assert!(matches!(second, Checked::Done { again: false, .. }));
    world.run("ed f1.py 30 x");
    let edited = Counts::from([("f1.py".into(), (1, 1))]);
    assert_eq!(world.counts("A", None), edited);
    assert!(world.review("A", None).complete);
}

#[test]
fn a_repeated_start_never_moves_a_turn() {
    let mut world = World::new();
    let turn = TurnKey::new("A", "1");
    let began = world.book.current("A");
    let folder = Some(world.main.clone());
    assert!(world.book.begin_turn(&turn, folder, now()).is_empty());
    assert_eq!(world.book.current("A"), began);
    world.book.end_turn(&turn, now()).unwrap();
    world.book.begin_turn(&turn, None, now());
    assert_ne!(world.book.current("A").0, turn);
}

#[test]
fn agents_on_another_host_count_in_the_turn_that_ran_when_their_command_started() {
    let mut world = World::new();
    world.begin("parent", "1");
    world.begin("child", "c1");
    let run = Run {
        chat: Some("child"),
        turn: Some("c1"),
        ..Run::default()
    };
    world.act("ed f1.py 5 x", run);
    let first = TurnKey::new("parent", "1");
    let ended = now() + ANNOUNCEMENT_DELAY;
    world.book.end_turn(&first, ended).unwrap();
    let second = TurnKey::new("parent", "2");
    let later = now() + 2 * ANNOUNCEMENT_DELAY;
    world.book.begin_turn(&second, None, later);
    let source = Source {
        host: "host".into(),
        name: "other".into(),
    };
    let children = ["child".to_owned()];
    for _ in 0..2 {
        let store = &mut world.book.store;
        let position = store.position("parent", "host").unwrap();
        let after = position.map_or(0, |position| position.after);
        let page = store.shared(&children, after, 0, false).unwrap();
        world.book.receive(&second, &[], &source, page).unwrap();
    }
    let edited = Counts::from([("f1.py".into(), (1, 1))]);
    assert_eq!(world.counts("parent", Some("1")), edited);
    assert_eq!(world.counts("parent", Some("2")), Counts::new());

    let resumed = TurnKey::new("resumed", "1");
    world.book.resume_turn(&resumed, None, later);
    let mut page = world.book.store.shared(&children, 0, 0, false).unwrap();
    page.more = true;
    world.book.receive(&resumed, &[], &source, page).unwrap();
    assert_eq!(world.counts("resumed", None), edited);
    assert_eq!(world.counts("resumed", Some("1")), Counts::new());
    assert!(!world.review("resumed", Some("1")).complete);
    let position = world.book.store.position("resumed", "host").unwrap();
    assert!(position.unwrap().working);
}

#[test]
fn expired_turns_free_their_contents_and_leave_the_rest_of_the_chat_incomplete() {
    let mut world = World::new();
    world.run("ed f1.py 5 x");
    let run = Run {
        turn: Some("2"),
        ..Run::default()
    };
    world.act("ed f2.py 5 y", run);
    let database = rusqlite::Connection::open(world.top.join("state/edits.sqlite3")).unwrap();
    let contents = || {
        let count = database.query_row("SELECT count(*) FROM contents", [], |row| row.get(0));
        count.unwrap()
    };
    let kept: i64 = contents();
    world.book.store.expire_turns(1).unwrap();
    assert!(!world.review("A", None).complete && world.review("A", Some("2")).complete);
    let edited = Counts::from([("f2.py".into(), (1, 1))]);
    assert_eq!(world.counts("A", None), edited);
    assert!(contents() < kept);
    world.book.store.expire_turns(0).unwrap();
    assert_eq!(contents(), 0);
    let run = Run {
        turn: Some("3"),
        ..Run::default()
    };
    world.act("ed f3.py 5 z", run);
    assert!(!world.review("A", None).complete && world.review("A", Some("3")).complete);
    world.book.store.forget("A").unwrap();
    assert_eq!(contents(), 0);
}

struct Alone(mpsc::UnboundedSender<(Instant, TurnEdits)>);

impl Surroundings for Alone {
    async fn ancestors(&self, _: &str) -> Vec<Ancestor> {
        Vec::new()
    }

    async fn publish(&self, _: &str, edits: TurnEdits) {
        self.0.send((Instant::now(), edits)).unwrap();
    }

    fn turn_ended(&self, _: TurnKey, _: i64) {}
}

#[tokio::test(start_paused = true)]
async fn a_busy_turn_publishes_every_other_second_and_at_once_when_it_ends() {
    let mut world = World::new();
    let turn = TurnKey::new("A", "1");
    let (events, received) = mpsc::channel(64);
    let (sender, mut published) = mpsc::unbounded_channel();
    let state = Store::open(&world.top.join("state")).unwrap();
    let unused = Book::new(state, world.top.join("home"));
    let book = std::mem::replace(&mut world.book, unused);
    let owner = Owner::new(book, Alone(sender), Default::default());
    let shutdown = CancellationToken::new();
    let running = tokio::spawn(owner.run(received, shutdown.clone()));
    let edit = async |item: usize, command: &str| {
        let start = now();
        let begun = Event::WorkStarted {
            turn: turn.clone(),
            folder: Some(world.mine.clone()),
            item: item.to_string(),
            work: work(&world.mine, command),
        };
        events.send((start, begun)).await.unwrap();
        world.pass(start);
        shell(&world.mine, command);
        let ended = ended(work(&world.mine, command), None);
        let end = ended.at;
        let done = Event::WorkEnded {
            turn: turn.clone(),
            folder: Some(world.mine.clone()),
            item: item.to_string(),
            ended,
        };
        events.send((end, done)).await.unwrap();
        world.pass(end);
    };
    let lines = |edits: &TurnEdits| {
        edits
            .files
            .iter()
            .map(|file| file.lines.unwrap().additions)
            .sum::<u64>()
    };

    edit(1, "ed f1.py 5 x").await;
    let (first, edits) = published.recv().await.unwrap();
    assert_eq!(lines(&edits), 1);
    edit(2, "ed f1.py 9 x").await;
    edit(3, "ed f2.py 9 x").await;
    let (second, edits) = published.recv().await.unwrap();
    assert_eq!((lines(&edits), second - first), (3, Duration::from_secs(2)));
    edit(4, "ed f3.py 9 x").await;
    events
        .send((now(), Event::TurnEnded { turn: turn.clone() }))
        .await
        .unwrap();
    let (last, edits) = published.recv().await.unwrap();
    assert_eq!((lines(&edits), last - second), (4, Duration::ZERO));
    assert!(edits.complete);
    let (settled, mut is_settled) = oneshot::channel();
    let threads = vec!["A".to_owned()];
    let (current, asked) = oneshot::channel();
    let thread = "A".to_owned();
    for event in [
        Event::Settle { threads, settled },
        Event::Asked { thread, current },
    ] {
        events.send((now(), event)).await.unwrap();
    }
    asked.await.unwrap();
    assert!(is_settled.try_recv().is_err());
    shutdown.cancel();
    running.await.unwrap().unwrap();
    let (_, unanswered) = published.recv().await.unwrap();
    assert!(!unanswered.complete && lines(&unanswered) == 4);
    assert!(published.recv().await.is_none());
}

#[test]
fn a_record_names_what_it_could_not_count() {
    let mut world = World::new();
    world.run("printf 'a\\0b' > image.png");
    let turn = TurnKey::new("A", "1");
    let first = world.book.store.publish(&turn).unwrap().unwrap();
    assert!(first.complete && first.files[0].lines.is_none() && !first.files[0].has_patch);
    assert!(world.book.store.publish(&turn).unwrap().is_none());

    world.run("head -c 9000000 /dev/zero | tr '\\0' 'a' > large.txt");
    let second = world.book.store.publish(&turn).unwrap().unwrap();
    assert!(!second.complete && second.revision > first.revision);
    assert_eq!(second.files.len(), 2);

    world.run("rm image.png large.txt");
    let undone = world.book.store.publish(&turn).unwrap().unwrap();
    assert!(undone.complete && undone.files.is_empty());
}

#[test]
fn files_past_the_list_keep_their_count_and_lines() {
    let mut world = World::new();
    world.run("mkdir many; for i in $(seq 300); do seq 2 > many/$i.txt; done");
    let edits = world
        .book
        .store
        .publish(&TurnKey::new("A", "1"))
        .unwrap()
        .unwrap();
    assert!(edits.complete);
    assert_eq!((edits.files.len(), edits.unlisted_files), (256, 44));
    assert_eq!(edits.unlisted_lines.unwrap().additions, 88);
}

#[test]
fn the_shared_fixture_is_what_the_gateway_sends() {
    let shared: serde_json::Value = serde_json::from_str(include_str!(
        "../../../protocol-fixtures/changes/turn-edits.json"
    ))
    .unwrap();
    for record in shared.as_object().unwrap().values() {
        let edits: TurnEdits = serde_json::from_value(record.clone()).unwrap();
        assert_eq!(serde_json::to_value(&edits).unwrap(), *record);
    }
}
