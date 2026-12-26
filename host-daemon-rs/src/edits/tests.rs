use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

use tokio::sync::mpsc;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::book::{Book, Moment, Work};
use super::content::Stamp;
use super::git::Leash;
use super::owner::{Event, Owner, Surroundings};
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
    ancestors: Vec<String>,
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
        for root in due {
            self.book.check(&root, &Leash::default()).unwrap();
        }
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
        let work = Work {
            folder: Some(folder.to_owned()),
            command: command.to_owned(),
            files: Vec::new(),
        };
        let start = now();
        let due = self
            .book
            .begin_work(&turn, &item, work, &self.ancestors, start)
            .unwrap();
        if !late {
            self.check(due);
        }
        self.pass(start);
        item
    }

    fn act(&mut self, command: &str, run: Run<'_>) {
        let folder = run.folder.unwrap_or(&self.mine).to_owned();
        let (chat, turn) = (run.chat.unwrap_or("A"), run.turn.unwrap_or("1"));
        if !self.book.follows(&TurnKey::new(chat, turn)) {
            self.begin(chat, turn);
        }
        let item = self.start(chat, turn, &folder, command, run.late);
        shell(if folder.exists() { &folder } else { &self.top }, command);
        let end = now();
        let due = self.book.end_work(chat, &item, None, end);
        if !run.unchecked {
            self.check(due);
        }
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
        let due = self.book.end_turn(&TurnKey::new("A", "1"), now());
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

const LAND: &str =
    "cd ../main; git merge -q --ff-only mine; git worktree remove ../mine; git branch -d mine";

#[test]
fn a_chat_is_credited_with_exactly_what_its_own_commands_changed() {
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
                let due = w.book.end_work("A", &item, Some("task".into()), now());
                w.check(due);
                w.book
                    .background("A", HashSet::from(["task".into()]), false, now());
                w.run("ls");
                w.outside("ed f1.py 5 x");
                let due = w.book.background("A", HashSet::new(), false, now());
                w.check(due);
            },
        ),
        Case {
            chat: "B",
            ..case("own background job, other chat edits", &[], |w| {
                let mine = w.mine.clone();
                let item = w.start("A", "1", &mine, "job", false);
                w.book.end_work("A", &item, Some("task".into()), now());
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
                let due = w.book.end_work("A", &item, None, now());
                w.check(due);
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
    world.ancestors = vec!["B".into(), "A".into()];
    let ended = TurnKey::new("B", "1");
    world.book.end_turn(&ended, now());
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

struct Alone(mpsc::UnboundedSender<(Instant, TurnEdits)>);

impl Surroundings for Alone {
    async fn ancestors(&self, _: &str) -> Vec<String> {
        Vec::new()
    }

    async fn publish(&self, _: &str, edits: TurnEdits) {
        self.0.send((Instant::now(), edits)).unwrap();
    }

    fn turn_ended(&self, _: TurnKey, _: Moment) {}
}

#[tokio::test(start_paused = true)]
async fn a_busy_turn_publishes_every_other_second_and_at_once_when_it_ends() {
    let world = World::new();
    let turn = TurnKey::new("A", "1");
    let (events, received) = mpsc::channel(64);
    let (sender, mut published) = mpsc::unbounded_channel();
    let state = Store::open(&world.top.join("state")).unwrap();
    let book = Book::new(state, world.top.join("home"));
    let owner = Owner::new(book, Alone(sender), Default::default());
    let shutdown = CancellationToken::new();
    let running = tokio::spawn(owner.run(received, shutdown.clone()));
    let edit = async |item: usize, command: &str| {
        let start = now();
        let begun = Event::WorkStarted {
            turn: turn.clone(),
            folder: Some(world.mine.clone()),
            item: item.to_string(),
            work: Work {
                folder: Some(world.mine.clone()),
                command: command.to_owned(),
                files: Vec::new(),
            },
        };
        events.send((start, begun)).await.unwrap();
        world.pass(start);
        shell(&world.mine, command);
        let end = now();
        let ended = Event::WorkEnded {
            turn: turn.clone(),
            item: item.to_string(),
            background: None,
        };
        events.send((end, ended)).await.unwrap();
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
    shutdown.cancel();
    running.await.unwrap().unwrap();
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
