# Change review

Every turn records which files the conversation and its agents changed, however
the agent made the change: an edit tool, a shell command or a script. The
changes pill above the composer and the row after the turn show that record.
Change review shows the same files as diffs and turns line comments into one
prompt in the composer. On iPhone and iPad it is a sheet opened from the pill;
on the Mac it is the inspector's Changes mode (the pill, ⇧⌘D, the toolbar's
Changes button or the command palette).

There are two scopes and no settings. **This Turn** is what the turn changed.
**Whole Chat** is everything the conversation changed.

## The record

`host-daemon-rs/src/edits/` owns the record. One row is one continuous change to
one file: `(thread, turn, time, checkout, path, before, after)`. Rows whose
contents meet join when they are read, so an undone edit cancels out. If
something else changed the file in between, that part is never counted.

A row credits the turn that started the command and each ancestor's turn
running then. Work an agent starts while its parent is idle belongs to the
parent's Whole Chat and to none of its turns.

### Checking a checkout

A command or edit tool opens a window. When it ends, the owner checks the
checkouts it could have written to. A command seen only when it ends gets its
window from the start its event proves. If the event proves none, its turn and
its ancestors' running turns are incomplete. So is the turn of a command that
turns out to have run when an earlier check passed over a change as someone
else's.

1. The folders are the working folder, unless the command `cd`s elsewhere, and
   the literal paths in the command, or the edit tool's paths. If the working
   folder is unknown, the turn is incomplete.
2. One `git status` lists candidates. A file counts when its change time lies
   inside a window. A deleted file uses its nearest existing folder's. Agents
   announce a command after starting it, so a window also holds the half second
   before, unless another command was running then.
3. `before` is the content at the previous check, else the version in `HEAD`.
   A checkout the command created started clean.
4. A file that is clean again without a commit was undone.
5. When `HEAD` moved, new reflog lines decide. The command's own commits and
   reverts count, limited to files changed inside the window. Pull, merge,
   rebase and switch count nothing.
6. During an unfinished merge only files edited on top of it count.
7. If a checkout the command used, or added with `git worktree add`, is gone
   afterwards, commits written during the window that reached the main checkout
   count. Any other missing path proves nothing.
8. A change or commit from the last second that no window holds may belong to a
   command not announced yet. The previous state stays until the next check.
9. If an unrelated conversation also had a window in the checkout since the last
   check, the change is left out and every affected turn is incomplete.

A background command keeps its window until its task ends. The end of a turn
forces a check. A turn ends its own windows except background ones.

### Where Claude's commands run

Codex names the working folder of each command. Claude names it only at the
start of a turn, and an earlier `cd` moves every later command. So when the
gateway starts a Claude process it registers a callback for finished commands
and edits (`PostToolUse` and `PostToolUseFailure` in an `initialize` control
request). Each callback carries the folder the command left behind, which is
where the next one starts. Commands announced together are announced again when
the folder changes. A resumed process registers again, so there is one source.

A subagent's commands and edits come from the same callback, with their own
folder and duration, and count in the turn running when they started. One that
starts between turns counts in Whole Chat only. An agent cut off during its work
never reports its last command, so its turn is incomplete.

The callback runs after the command, so it can't block, deny or change it. The
pipe reader answers before it does anything else with the line. If the gateway
is busy, Claude waits at most a tenth of a second. If it is gone, Claude keeps
the result. Neither loses the folder or adds anything to the conversation.

Nothing waits for the registration. If Claude doesn't confirm it
(`hooks_applied`), or finishes a command without a callback, the folder is
unknown and the turns are incomplete.

### Cost

One queue serves the whole host. It runs one single-threaded Git check at a
time, then rests three times as long as the check took, so checks use at most a
quarter of one core however many agents run. Requests for one checkout merge. A
check that meets an unclaimed change from the last second runs again once, a
second later. A file that changes while it is read is read once more. If it
still changes, or someone else changed it, the turn is incomplete.
No agent waits for a check. There is no file watcher, polling or idle work.

| Bound | Limit | Beyond it |
|---|---|---|
| Git processes per check | 3 | |
| Time per check | 2 s | The turn is incomplete |
| Files opened and bytes read per check | 512 and 8 MiB | The file has no line counts and the turn is incomplete |
| Content and paths kept in memory | 64 MiB | The oldest checkout starts from `HEAD` and the record again |
| Content kept on disk | 256 MiB | The oldest patches expire. Their turns become incomplete in review |
| Turns kept | 10,000 | The oldest tenth is deleted. Whole Chat is incomplete for their conversations |
| Reviews read at once | 2 | The next one waits |
| Agent events waiting | 4,096 | Every running turn is incomplete |

### Agents on other hosts

Each gateway records its own agents. When a turn ends, and when a review opens
on a running turn or Whole Chat, the parent's gateway asks each host where the
conversation started agents for rows it hasn't received (`agent/edits/read` over
the cluster link). It asks nothing else and keeps no connection open for this.
The other host first checks what its ended commands changed and waits for its own
agents' hosts. Rows are credited by the start of their command, and the checkout
reads `host:path`. If the host can't answer and an agent there may have worked,
the turn is incomplete. So is a turn the gateway joined midway, when a row is
older than what it saw of that turn. A command there that outlives the turn is
added the next time that host is read. A file over 1 MiB arrives without content.

### What is not recorded

Files outside Git and ignored files are not shown. Mode-only changes are not
shown. A person editing the same file during a command, or in the half second
before it, is counted with it. A detached process is missed until something
touches the checkout again. A command that ends while the gateway is down is
missed. When an agent's command starts within half a second after its parent's
turn ended, the change isn't added to that turn. `merge --squash` and
`cherry-pick -n` copy other people's work without a merge to recognize. What
they change, and what is edited before the next check, is left out and the turn
is incomplete.
Tools other than commands and
edit tools open no window. Turns from before the record have none.

## Contracts

`TurnEdits` is `{turnId, revision, complete, checkouts, files, unlistedFiles,
unlistedLines?}`. A file is `{path, checkout, kind, lines?, hasPatch}`, where
`checkout` indexes `checkouts` and `kind` is `added`, `edited` or `deleted`. It
holds names, kinds and counts, never contents. At most 256 files are listed; the
rest are counted in `unlistedFiles` and `unlistedLines`.

- No record means the turn is unknown to the gateway, and nothing is shown.
- `complete: false` means something is missing. Show the files without a total.
  With no files, it is unknown whether anything changed.
- A complete record without files means the turn's edits cancelled out.
- A file without `lines` in a complete turn is binary.

History pages and live items carry the record as `rcTurnEdits` on one entry per
turn, at most 512 KiB per page. `edits/updated` (`{threadId, edits}`) replaces it
live and on replay, for clients that subscribed to that conversation and no
others. A busy turn sends one
every two seconds at most, and its end sends one at once. Clients keep the
record with the higher `revision`.

`edits/read` (`{threadId, turnId?}`) answers `{complete, checkouts, files,
unlistedFiles, capturedAtMs}`, for the whole conversation without `turnId`. Each
file adds `patch`, which holds only hunks, an `omitted` reason (`tooLarge`,
`reviewFull` or `expired`) and `replacedInvalidUtf8`. A file's patch is at most
256 KiB and a review 4 MiB and 2,000 files.

A gateway from before the record refuses `edits/read`. Clients then say to
update RemoteCoder on that host, and ask again on every open and refresh.

## Changes pill

The pill shows the newest turn's record: its line total, or the number of files
when lines are unknown. It is hidden when that turn has no record or changed
nothing. An incomplete turn shows its count as `20+` without a line total, or only
This Turn when no file is known. It never shows zero. At the largest text sizes
the pill drops its name before it would cut the number.

## Change footprint

A settled turn with known edits ends in its own transcript row, after the
reply and its outcome. The row reads the turn's `TurnEdits` record and makes
no request. `ChangeFootprint` prepares it once per record: the exact file
count, the total, and the files grouped by the first folder where their
paths differ. More than three files show the bar and at most six areas, with
the smallest merged into Other. Three or fewer are listed directly, and a
single file is listed alone. Several checkouts add their folder name to the
path.

- A turn whose record is incomplete shows its count as `20+ files`, which
  screen readers hear as “at least 20 files”, and no total. A turn with
  nothing known has no row. Neither shows zero or a warning.
- Removing every edit removes the row, because a complete record without
  files replaces the earlier one.
- Opening an area is row state (`TranscriptRowPresentation.openArea`) and
  lists at most eight rows, the last one counting the files left out, so the
  opened card stays on screen while the chat follows its end.
- A file opens alone with its patch, its place in the area, the previous and
  next file in area order, and comments. All opens the whole turn in change
  review. Both read the same loaded review, so notes and patches survive the
  switch, and its counts and order replace the tapped card's once it loads.

## Review

- `ChangeReviewModel` owns one review: its conversation, scope, load task,
  collapsed files and comments. A newer read supersedes an older one. The pill
  opens This Turn, and ⇧⌘D opens Whole Chat when the newest turn has no record.
- On Mac the Changes tab stays open across chat switches. It shows the new
  conversation’s loaded counts when available. Choose Review to fetch patches.
  Details and visuals can temporarily replace an open review without interrupting it.
- The review reads when it opens, when the scope changes and on Refresh. It
  never refreshes by itself, so the diff doesn't move while someone reads it. A
  failed refresh keeps the last review with the time it was read.
- `UnifiedDiff` in Core and `diffHunks` on the web are the patch parsers. The
  native `ChangeReviewPreparation` and the web worker build rows off the main
  thread: highlighting, word emphasis for paired lines, and gaps. They prepare at
  most 10,000 lines; later files say so.
- An incomplete review counts `20+ files` and gives no line total. It adds no
  warning. Only a review with nothing to list says that it couldn't count.
- A comment is anchored to its checkout, path, side and line. A comment whose
  line is no longer shown stays listed and editable. The prompt groups comments
  by checkout and quotes at most 200 characters of a line. Adding comments
  checks the conversation again and never sends the message.
- Closing the review keeps written comments with their conversation until
  another review writes its own.

## Decisions

- Two scopes replace Branch, Uncommitted, Staged, Unstaged and Since. Those
  compared repositories, so they counted other people's and other agents' work
  as this conversation's.
- The gateway compares files instead of reading provider edit records. Agents
  often edit through the shell, and providers record only their own tools.
- Change times inside a command's window prove authorship better than status
  alone. In three days of real commands, 191 of 194 changes lay in a checkout the
  rules find, and one of 191 had an unrelated agent working at the same time.
- Commits are read from the reflog instead of a Git hook. Agents' environments
  stay untouched.
- Rows are stored with contents, so a review still works after the checkout is
  gone.
- A review lists unknown changes as unknown. A wrong total is worse than none.
