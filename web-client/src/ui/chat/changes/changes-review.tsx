import { ChevronRight, Copy, FileText, Link, MessageSquareText, MoreHorizontal, Trash2 } from "lucide-react";
import { memo, useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { addressKey, object } from "../../../protocol/boundary";
import {
  type ChangeFile,
  changeDetail,
  changeNotices,
  changesPillLabel,
  changesStartPoints,
  type DiffLine,
  editOriginLabel,
  formatSinceTime,
  type ReviewNote,
  readChangeSummary,
  readConversationChanges,
  readNewestTurnId,
  readReplyChanges,
  reviewAnchor,
  reviewAnchorKey,
  reviewCommentsPrompt,
  turnChangesTitle,
} from "../../../workspace/conversation-changes";
import { type ChangesView, selectedChangesView } from "../../../workspace/conversation-marks";
import type { Conversation, Row } from "../../../workspace/conversation-session";
import { userMessageText } from "../../../workspace/user-message-text";
import { condensedPath } from "../../../workspace/working-directory-path";
import { ContextMenu, useContextMenu } from "../../design-system/context-menu";
import { Dialog } from "../../design-system/dialog";
import { Menu, MenuItem } from "../../design-system/menu";
import { ReadStatus, useRead } from "../../remote-operations";
import { useRun, useWorkspace } from "../../workspace-context";
import type { PreparedFile, PreparedRow } from "./change-review-preparation";

const lineStep = 2_000;

export const ChangesReview = memo(function ChangesReview({
  conversation,
  close,
  reply,
}: {
  reply?: import("../../../workspace/reply-edits").ReplyReview;
  conversation: Conversation;
  close(): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const address = conversation.address;
  const schema = useSyncExternalStore(
    workspace.subscribe,
    () => workspace.conversationMarks(address)?.marks?.schemaVersion,
  );
  const savedView = useSyncExternalStore(workspace.subscribe, () =>
    selectedChangesView(workspace.conversationMarks(address)?.marks, address.threadId),
  );
  const supportsViews = (schema ?? 0) >= 4;
  const [localView, setLocalView] = useState<ChangesView | null>(null);
  const view = supportsViews ? savedView : (localView ?? undefined);
  const identity = addressKey(address);
  const [transport] = useState(() => workspace.featureTransport(address));
  const cwd = conversation.header.cwd;
  const needsCheckouts = !reply && (!view || view.kind === "git");
  const inventory = useRead(`${identity}:${cwd}:changes:${needsCheckouts}`, (signal) =>
    !needsCheckouts
      ? Promise.resolve(undefined)
      : readChangeSummary(transport, address.threadId, cwd, undefined, signal),
  );
  const [selectedRoot, setSelectedRoot] = useState<string>();
  const directory = selectedRoot ?? inventory.value?.primary ?? cwd;
  const directories = [...new Set([...(inventory.value?.roots ?? []), cwd])];
  const effectiveView =
    (!view || (view.kind === "git" && view.source === "branch")) &&
    inventory.value?.sources[directory] === "uncommitted"
      ? { kind: "git" as const, source: "uncommitted" as const }
      : view;
  const read = useRead(
    JSON.stringify(
      reply
        ? [identity, "reply", reply.turnId]
        : [identity, directory, effectiveView, view?.kind === "lastTurn" ? conversation.activeTurnId : null],
    ),
    (signal) =>
      reply
        ? readReplyChanges(transport, address.threadId, reply, signal)
        : readConversationChanges(transport, address.threadId, directory, effectiveView, signal),
  );
  useEffect(() => {
    if (reply) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const unsubscribe = transport.subscribe((frame) => {
      if (!["turn/completed", "item/completed", "item/shellEdits"].includes(frame.method ?? "")) return;
      const params = object(frame.params);
      if (
        params.threadId !== address.threadId ||
        (frame.method === "item/completed" && object(params.item).type !== "fileChange") ||
        timer
      )
        return;
      timer = setTimeout(() => {
        timer = undefined;
        inventory.refresh();
        read.refresh();
      }, 250);
    });
    return () => {
      unsubscribe();
      clearTimeout(timer);
    };
  }, [transport, address.threadId, inventory.refresh, read.refresh, reply]);
  const [collapsed, setCollapsed] = useState<ReadonlySet<string>>(new Set());
  const [notes, setNotes] = useState<ReadonlyMap<string, ReviewNote>>(
    () =>
      new Map(
        workspace
          .keptReviewNotes(address)
          .filter((note) => note.anchor.replyId === reply?.turnId)
          .map((note) => [reviewAnchorKey(note.anchor), note]),
      ),
  );
  const [focusedNote, setFocusedNote] = useState<string>();
  useEffect(
    () =>
      workspace.keepReviewNotes(address, [
        ...workspace.keptReviewNotes(address).filter((note) => note.anchor.replyId !== reply?.turnId),
        ...notes.values(),
      ]),
    [workspace, address, notes, reply],
  );
  const editNote = (key: string, text: string) =>
    setNotes((previous) => {
      const note = previous.get(key);
      return note ? new Map(previous).set(key, { ...note, text }) : previous;
    });
  const deleteNote = (key: string) =>
    setNotes((previous) => {
      const next = new Map(previous);
      next.delete(key);
      return next;
    });
  const written = [...notes.values()].filter((note) => note.text.trim());
  const result = read.value?.status === "ready" ? read.value : undefined;
  const prepared = usePreparedFiles(result?.files);
  const roots = [...new Set(result?.files.map((file) => file.root))];

  const container = useRef<HTMLDivElement>(null);
  const [focus, setFocus] = useState<string>();
  const target =
    result?.files.findLastIndex((file) =>
      focus ? file.editId === focus : reply?.path !== undefined && file.originalPath === reply.path,
    ) ?? -1;
  useEffect(() => {
    if (target >= 0 && prepared.files)
      container.current?.querySelectorAll(".change-file")[target]?.scrollIntoView({ block: "start" });
  }, [prepared.files, target]);
  const jump = (id: string) => {
    const index = result?.files.findIndex((file) => file.editId === id);
    if (index === undefined || index < 0) return;
    const file = result?.files[index];
    if (!file) return;
    setCollapsed((previous) => {
      const next = new Set(previous);
      next.delete(fileKey(file, index));
      return next;
    });
    setFocus(id);
  };
  const lineMenu = useContextMenu<{ file: ChangeFile; line: DiffLine }>();
  const [lineLimit, setLineLimit] = useState(lineStep);
  const comment = (file: ChangeFile, line: DiffLine) => {
    const anchor = result && reviewAnchor(file, line, result.comparison);
    if (getSelection()?.toString() || !anchor) return;
    const key = reviewAnchorKey(anchor);
    setNotes((previous) => (previous.has(key) ? previous : new Map(previous).set(key, { anchor, text: "" })));
    setFocusedNote(key);
  };
  const noteProps = { notes, focusedNote, setFocusedNote, editNote, deleteNote };
  const turnTitle = turnChangesTitle(conversation.activeTurnId);
  const mode = view?.kind === "git" ? view.source : (view?.kind ?? "branch");
  const rows = conversation.rows;
  const startPoints = useMemo(() => changesStartPoints(rows.flatMap(promptMessage)), [rows]);
  const since =
    result?.scope?.kind === "conversation" && result.scope.window.kind === "since"
      ? { atMs: result.scope.window.atMs ?? null }
      : undefined;
  const home = workspace.homePath(address.hostId);
  const displayPath = (path: string) => condensedPath(path, home);
  const select = (view: ChangesView) => {
    if (supportsViews) run(() => workspace.selectChangesView(address, view));
    else setLocalView(view);
  };
  const startNow = () =>
    run(async () => {
      const turnId = await readNewestTurnId(transport, address.threadId);
      workspace.selectChangesView(address, {
        kind: "since",
        turnId,
        boundary: "end",
      });
    });
  return (
    <Dialog title={reply?.title ?? "Changes"} close={close} wide>
      <div ref={container} className="changes-review">
        <div className="panel-toolbar changes-toolbar">
          {reply ? (
            <span>
              Reply
              {reply.date !== undefined &&
                " · " +
                  new Date(reply.date).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })}
            </span>
          ) : (
            <>
              <label className="panel-fields">
                Compare
                <select
                  value={mode}
                  onChange={(event) => {
                    const mode = event.target.value;
                    if (mode === "branch") select({ kind: "git", source: "branch" });
                    else if (mode === "lastTurn") select({ kind: "lastTurn" });
                    else if (mode === "now") startNow();
                    else if (mode.startsWith("start:"))
                      select({ kind: "since", turnId: mode.slice("start:".length), boundary: "start" });
                    else if (mode === "uncommitted" || mode === "staged" || mode === "unstaged")
                      select({ kind: "git", source: mode });
                  }}
                >
                  <option value="branch">Branch</option>
                  <option value="uncommitted">Uncommitted</option>
                  <option value="staged">Staged</option>
                  <option value="unstaged">Unstaged</option>
                  {supportsViews && (
                    <>
                      <option value="lastTurn">{turnTitle}</option>
                      {view?.kind === "since" && (
                        <option value="since">{changesPillLabel(view, since)}</option>
                      )}
                      <optgroup label="Start From">
                        <option value="now">Now</option>
                        {startPoints.map((point) => (
                          <option key={point.turnId} value={`start:${point.turnId}`}>
                            {point.atMs === undefined
                              ? point.preview
                              : `${point.preview} · ${formatSinceTime(point.atMs)}`}
                          </option>
                        ))}
                      </optgroup>
                    </>
                  )}
                </select>
              </label>
              {mode !== "lastTurn" && mode !== "since" && (
                <label className="panel-fields">
                  Checkout
                  <select value={directory} onChange={(event) => setSelectedRoot(event.target.value)}>
                    {directories.map((root) => (
                      <option key={root} value={root}>
                        {root}
                      </option>
                    ))}
                  </select>
                </label>
              )}
            </>
          )}
          <button
            type="button"
            onClick={() => {
              if (!reply) inventory.refresh();
              read.refresh();
            }}
          >
            Refresh
          </button>
        </div>
        <ReadStatus
          loading={read.loading}
          error={
            reply && read.error && result?.capturedAtMs !== undefined
              ? "Couldn’t refresh · Last read " + formatSinceTime(result.capturedAtMs)
              : read.error
          }
        />
        {inventory.error && <p className="subtle">Checkout inventory unavailable: {inventory.error}</p>}
        {inventory.value?.complete === false && <p className="subtle">Some checkouts could not be read.</p>}
        {read.value?.status === "unavailable" && (
          <div className="changes-message" role="status">
            {unavailable(read.value.reason, displayPath(directory))}
          </div>
        )}
        {read.value?.status === "noRecentEdits" && (
          <div className="changes-message" role="status">
            <h3>No Recent Edits</h3>
            {!read.value.complete && <p>Some history couldn’t be read, so edits may be missing.</p>}
          </div>
        )}
        {read.value?.status === "anchorMissing" && (
          <div className="changes-message" role="status">
            <h3>Start Point Not Found</h3>
            <p>
              {read.value.complete
                ? "That turn is no longer in this conversation."
                : "That turn is further back than the history this can read."}
            </p>
            <button type="button" onClick={() => select({ kind: "git", source: "branch" })}>
              Show Branch Changes
            </button>
          </div>
        )}
        {result && (
          <>
            {reply && result.files.length === 0 && result.unlisted === 0 ? (
              <div className="changes-message" role="status">
                <h3>Reply Edits Unavailable</h3>
                <p>This reply’s edit record couldn’t be found.</p>
              </div>
            ) : (
              <p className="subtle">
                {reply ? (
                  <>
                    {result.files.length
                      ? replySummary(result.files, result.complete)
                      : "Reply edits unavailable"}
                    {result.files.length > 0 &&
                      reply.path &&
                      !result.files.some((file) => file.originalPath === reply.path) && (
                        <span> · Diff unavailable · {reply.path.split("/").at(-1)}</span>
                      )}
                    {result.scope?.kind === "conversation" &&
                      result.scope.commands > 0 &&
                      (!result.complete || !result.files.some((file) => file.origin)) && (
                        <span>
                          {" "}
                          ·{" "}
                          {result.scope.commands === 1
                            ? "1 command ran. Some changes may be missing."
                            : `${result.scope.commands} commands ran. Some changes may be missing.`}
                        </span>
                      )}
                  </>
                ) : result.files.length ? (
                  `${mode === "lastTurn" ? turnTitle : result.label} · ${result.files.length} ${result.complete ? (result.files.length === 1 ? "file" : "files") : "loaded files"} · ${result.files.every((file) => file.hasLineCounts) ? `+${result.files.reduce((sum, file) => sum + file.additions, 0)} −${result.files.reduce((sum, file) => sum + file.deletions, 0)}` : "Line counts unavailable"}`
                ) : result.complete ? (
                  "No changes"
                ) : (
                  "Change coverage is incomplete"
                )}
              </p>
            )}
            {reply && roots.length > 1 && (
              <label className="panel-fields">
                Checkout
                <select
                  value=""
                  onChange={(event) => {
                    const target = result.files.findIndex((file) => file.root === event.target.value);
                    container.current
                      ?.querySelectorAll(".change-file")
                      [target]?.scrollIntoView({ block: "start" });
                  }}
                >
                  <option value="" disabled>
                    Jump to checkout
                  </option>
                  {roots.map((root) => (
                    <option key={root} value={root}>
                      {displayPath(root)}
                    </option>
                  ))}
                </select>
              </label>
            )}
            {result.files.length > 1 && (
              <div className="changes-fold">
                <button
                  type="button"
                  onClick={() =>
                    setCollapsed(new Set(result.files.map((file, index) => fileKey(file, index))))
                  }
                >
                  Collapse All
                </button>
                <button type="button" onClick={() => setCollapsed(new Set())}>
                  Expand All
                </button>
              </div>
            )}
            {prepared.error && <p className="inline-error">{prepared.error}</p>}
            {!result.files.length && notes.size > 0 && (
              <NotesOutside entries={[...notes.values()]} {...noteProps} />
            )}
            {result.files.length > 0 && (
              <div className="change-files">
                {(() => {
                  const focused = target >= 0 ? result.files[target] : undefined;
                  const reserved =
                    !focused || collapsed.has(fileKey(focused, target))
                      ? 0
                      : Math.min(lineStep, prepared.files?.[target]?.rows.length ?? 0);
                  let remaining = lineLimit - reserved;
                  let hidden = 0;
                  const shownNotes = new Set<string>();

                  const sections = result.files.map((file, index) => {
                    const key = fileKey(file, index);
                    const preparation = prepared.files?.[index];
                    const folded = collapsed.has(key);
                    const rows = folded || !preparation ? 0 : preparation.rows.length;
                    const reservedHere = index === target ? reserved : 0;
                    const shown = Math.min(rows, remaining + reservedHere);
                    remaining -= shown - reservedHere;
                    hidden += rows - shown;
                    for (const row of preparation?.rows.slice(0, folded ? undefined : shown) ?? []) {
                      const anchor = row.kind === "line" && reviewAnchor(file, row.line, result.comparison);
                      if (anchor) shownNotes.add(reviewAnchorKey(anchor));
                    }
                    return (
                      <ChangeFileSection
                        key={key}
                        file={file}
                        preparation={preparation}
                        rootLabel={
                          (reply || roots.length > 1) && result.files[index - 1]?.root !== file.root
                            ? displayPath(file.root)
                            : undefined
                        }
                        collapsed={folded}
                        shownRows={shown}
                        jump={jump}
                        showLines={() => {
                          setLineLimit((limit) => limit + lineStep);
                          if (file.editId) setFocus(file.editId);
                        }}
                        toggle={() =>
                          setCollapsed((previous) => {
                            const next = new Set(previous);
                            if (!next.delete(key)) next.add(key);
                            return next;
                          })
                        }
                        comment={comment}
                        comparison={result.comparison}
                        {...noteProps}
                        lineTriggers={lineMenu.triggerProps}
                        consumeHold={lineMenu.consumeHold}
                      />
                    );
                  });
                  const outside = [...notes.entries()]
                    .filter(([key]) => !shownNotes.has(key))
                    .map(([, note]) => note);
                  return (
                    <>
                      {sections}
                      {hidden > 0 && (
                        <button
                          type="button"
                          className="change-more"
                          onClick={() => setLineLimit((limit) => limit + lineStep)}
                        >
                          Show {Math.min(hidden, lineStep).toLocaleString()} more lines
                        </button>
                      )}
                      {outside.length > 0 && <NotesOutside entries={outside} {...noteProps} />}
                    </>
                  );
                })()}
              </div>
            )}
            <ContextMenu surface={lineMenu.surface}>
              {lineMenu.subject && (
                <>
                  {commentable(lineMenu.subject.file, lineMenu.subject.line) && (
                    <MenuItem
                      icon={<MessageSquareText size={16} />}
                      onSelect={() =>
                        lineMenu.subject && comment(lineMenu.subject.file, lineMenu.subject.line)
                      }
                    >
                      Comment
                    </MenuItem>
                  )}
                  <MenuItem
                    icon={<Copy size={16} />}
                    onSelect={() => {
                      const text = lineMenu.subject?.line.text;
                      if (text !== undefined) run(() => navigator.clipboard.writeText(text));
                    }}
                  >
                    Copy Line
                  </MenuItem>
                  {lineNumber(lineMenu.subject.line) !== undefined && lineMenu.subject.file.path && (
                    <MenuItem
                      icon={<Link size={16} />}
                      onSelect={() => {
                        const subject = lineMenu.subject;
                        if (subject?.file.path)
                          run(() =>
                            navigator.clipboard.writeText(`${subject.file.path}:${lineNumber(subject.line)}`),
                          );
                      }}
                    >
                      Copy Location
                    </MenuItem>
                  )}
                </>
              )}
            </ContextMenu>
            <div className="changes-notices">
              {changeNotices(result).map((notice) => (
                <p key={notice}>{notice}</p>
              ))}
              {changeDetail(result, displayPath) && (
                <p className="subtle">{changeDetail(result, displayPath)}</p>
              )}
            </div>
          </>
        )}
        {!result && notes.size > 0 && <NotesOutside entries={[...notes.values()]} {...noteProps} />}
      </div>
      {written.length > 0 && (
        <div className="review-comment-bar">
          <button
            type="button"
            className="icon-button"
            aria-label="Discard the comments"
            title="Discard the comments"
            onClick={() => setNotes(new Map())}
          >
            <Trash2 size={17} />
          </button>
          <button
            type="button"
            className="primary"
            onClick={() =>
              run(() => {
                if (reply && result) {
                  const order = new Map(result.files.map((file, i) => [file.editId, i]));
                  written.sort(
                    (a, b) =>
                      (order.get(a.anchor.editId) ?? Infinity) - (order.get(b.anchor.editId) ?? Infinity) ||
                      a.anchor.line - b.anchor.line,
                  );
                }
                const prompt = reviewCommentsPrompt(written);
                if (!prompt) return;
                workspace.appendReviewComment(address, prompt);
                workspace.keepReviewNotes(
                  address,
                  workspace.keptReviewNotes(address).filter((note) => note.anchor.replyId !== reply?.turnId),
                );
                close();
              })
            }
          >
            <MessageSquareText size={16} />
            {written.length === 1 ? "Add Comment to Message" : `Add ${written.length} Comments to Message`}
          </button>
        </div>
      )}
    </Dialog>
  );
});

function replySummary(files: ChangeFile[], complete: boolean) {
  const distinct = new Set(files.map((file) => file.originalPath)).size;
  const text = distinct + (distinct === 1 ? " file" : " files");
  if (!complete) return `${text} · Some edits unavailable`;
  if (distinct !== files.length || !files.every((file) => file.hasLineCounts)) return text;
  return (
    text +
    " · +" +
    files.reduce((sum, file) => sum + file.additions, 0) +
    " −" +
    files.reduce((sum, file) => sum + file.deletions, 0)
  );
}

function promptMessage(row: Row) {
  const item = row.entry.item;
  if (item.type !== "userMessage" || item.rcInput?.kind === "agent" || row.steer) return [];
  const text = item.content
    .map((input) => {
      if (input.type !== "text") return "";
      const message = userMessageText(input.text);
      return message.inline
        ? message.inline.map((run) => (run.type === "text" ? run.text : run.entry.text)).join("")
        : message.body;
    })
    .join("\n");
  return [{ turnId: row.entry.turnId, text, atMs: row.entry.startedAtMs }];
}

function unavailable(reason: string, folder: string) {
  const [title, description] = {
    missingDirectory: ["Folder Not Found", `${folder} doesn’t exist on this host.`],
    notRepository: ["Not a Git Repository", `${folder} isn’t inside a Git repository.`],
    noBaseBranch: ["No Base Branch", "There’s no main or master branch to compare with."],
    noMergeBase: ["No Shared History", "This branch has no commit in common with its base."],
  }[reason] ?? ["Couldn’t Read Changes", reason];
  return (
    <>
      <h3>{title}</h3>
      <p>{description}</p>
    </>
  );
}

const fileKey = (file: ChangeFile, index: number) => JSON.stringify([file.root, file.path, index]);
const lineNumber = (line: DiffLine) => (line.kind === "deletion" ? line.oldNumber : line.newNumber);
const commentable = (file: ChangeFile, line: DiffLine) =>
  Boolean(file.path) && line.kind !== "header" && lineNumber(line) !== undefined;

function usePreparedFiles(files: readonly ChangeFile[] | undefined) {
  const worker = useRef<Worker>(undefined);
  const sequence = useRef(0);
  const [state, setState] = useState<{
    source?: readonly ChangeFile[];
    files?: PreparedFile[];
    error?: string;
  }>({});
  useEffect(() => {
    const created = new Worker(new URL("/changes.worker.js", location.href), { type: "module" });
    worker.current = created;
    return () => {
      created.terminate();
      worker.current = undefined;
    };
  }, []);
  useEffect(() => {
    const current = worker.current;
    if (!current || !files) return;
    const id = ++sequence.current;
    const receive = ({ data }: MessageEvent<{ id: number; files?: PreparedFile[]; error?: string }>) => {
      if (data.id !== id) return;
      setState(data.error ? { source: files, error: data.error } : { source: files, files: data.files });
    };
    const fail = () => setState({ source: files, error: "The changes couldn’t be prepared for display." });
    current.addEventListener("message", receive);
    current.addEventListener("error", fail);
    current.postMessage({ id, files: files.map((file) => ({ patch: file.patch, path: file.path })) });
    return () => {
      current.removeEventListener("message", receive);
      current.removeEventListener("error", fail);
    };
  }, [files]);
  return state.source === files ? state : {};
}

const statusBadges = {
  added: ["A", "added"],
  deleted: ["D", "deleted"],
  modified: ["M", "modified"],
  renamed: ["R", "renamed"],
  copied: ["C", "copied"],
} as const;

const ChangeFileSection = memo(function ChangeFileSection({
  file,
  preparation,
  rootLabel,
  collapsed,
  shownRows,
  jump,
  showLines,
  toggle,
  comment,
  comparison,
  lineTriggers,
  consumeHold,
  ...noteProps
}: NoteProps & {
  file: ChangeFile;
  preparation: PreparedFile | undefined;
  rootLabel: string | undefined;
  collapsed: boolean;
  shownRows: number;
  jump(id: string): void;
  showLines(): void;
  toggle(): void;
  comment(file: ChangeFile, line: DiffLine): void;
  comparison: string;
  lineTriggers: ReturnType<typeof useContextMenu<{ file: ChangeFile; line: DiffLine }>>["triggerProps"];
  consumeHold(): boolean;
}) {
  const run = useRun();
  const path = file.path ?? "Path unavailable";
  const slash = path.lastIndexOf("/");
  const status = preparation?.status;
  const [letter, description] = preparation?.conflict
    ? ["!", "conflict"]
    : status
      ? statusBadges[status.kind]
      : ["", ""];
  const rows = preparation?.rows.slice(0, shownRows) ?? [];
  const noteCount = [...noteProps.notes.values()].filter((note) =>
    file.editId
      ? note.anchor.replyId === file.replyId && note.anchor.editId === file.editId
      : note.anchor.comparison === comparison &&
        note.anchor.root === file.root &&
        note.anchor.path === file.path,
  ).length;
  const digits = String(
    Math.max(0, ...rows.map((row) => (row.kind === "line" ? (lineNumber(row.line) ?? 0) : 0))),
  ).length;
  return (
    <section className="change-file">
      {rootLabel && <p className="change-root">{rootLabel}</p>}
      <header className="change-file-header">
        <button
          type="button"
          className="change-file-toggle"
          aria-expanded={!collapsed}
          title={status && "from" in status ? `${description} from ${status.from}` : description}
          onClick={toggle}
        >
          <ChevronRight size={14} className="change-chevron" />
          {letter && (
            <span className={`change-status ${preparation?.conflict ? "conflict" : status?.kind}`}>
              {letter}
            </span>
          )}
          <span className="change-path">
            <span className="change-basename">
              {slash >= 0 && (
                <>
                  <span className="change-directory">
                    <bdi>{path.slice(0, slash)}</bdi>
                  </span>
                  <span className="change-slash">/</span>
                </>
              )}
              <strong>{path.slice(slash + 1)}</strong>
            </span>
            {editOriginLabel(file.origin) && <small>{editOriginLabel(file.origin)}</small>}
            {file.editPosition && <small>{file.editPosition}</small>}
          </span>
          {noteCount > 0 && (
            <span
              className="change-note-count"
              title={noteCount === 1 ? "1 comment" : `${noteCount} comments`}
            >
              <MessageSquareText size={13} />
              {noteCount}
            </span>
          )}
          {file.hasLineCounts && (
            <span className="change-counts">
              <span className="added">+{file.additions}</span>{" "}
              <span className="removed">−{file.deletions}</span>
            </span>
          )}
        </button>
        <Menu label="File actions" icon={<MoreHorizontal size={16} />}>
          {file.previousEdit && (
            <MenuItem onSelect={() => file.previousEdit && jump(file.previousEdit)}>Previous Edit</MenuItem>
          )}
          {file.nextEdit && (
            <MenuItem onSelect={() => file.nextEdit && jump(file.nextEdit)}>Next Edit</MenuItem>
          )}
          {file.path && (
            <MenuItem
              icon={<Copy size={16} />}
              onSelect={() => file.path && run(() => navigator.clipboard.writeText(file.path ?? ""))}
            >
              Copy Path
            </MenuItem>
          )}
          <MenuItem
            icon={<FileText size={16} />}
            onSelect={() => run(() => navigator.clipboard.writeText(file.patch))}
          >
            Copy Patch
          </MenuItem>
          <MenuItem icon={<ChevronRight size={16} />} onSelect={toggle}>
            {collapsed ? "Expand" : "Collapse"}
          </MenuItem>
        </Menu>
      </header>
      {!collapsed && file.laterAt !== undefined && (
        <p className="change-notice">Edited again {formatSinceTime(file.laterAt)}</p>
      )}
      {!collapsed &&
        (!preparation ? (
          <p className="change-notice">Preparing…</p>
        ) : !preparation.rows.length ? (
          <p className="change-notice">{fileNotice(file, preparation)}</p>
        ) : !rows.length ? (
          <button type="button" className="change-more" onClick={showLines}>
            Show lines
          </button>
        ) : (
          <div
            className="change-rows"
            style={{ "--gutter": `${Math.max(digits, 1)}ch` } as React.CSSProperties}
          >
            {rows.map((row) => (
              <ChangeRow
                key={row.key}
                file={file}
                row={row}
                comment={comment}
                comparison={comparison}
                triggers={lineTriggers}
                consumeHold={consumeHold}
                {...noteProps}
              />
            ))}
            {file.replacedInvalidUtf8 && (
              <p className="change-notice">Some bytes aren’t valid UTF-8 and show as �.</p>
            )}
          </div>
        ))}
    </section>
  );
});

function ChangeRow({
  file,
  row,
  comment,
  comparison,
  triggers,
  consumeHold,
  ...noteProps
}: NoteProps & {
  file: ChangeFile;
  row: PreparedRow;
  comment(file: ChangeFile, line: DiffLine): void;
  comparison: string;
  triggers: ReturnType<typeof useContextMenu<{ file: ChangeFile; line: DiffLine }>>["triggerProps"];
  consumeHold(): boolean;
}) {
  if (row.kind === "gap")
    return (
      <div className="change-gap">
        <MoreHorizontal size={13} />
        {row.hidden !== undefined && (
          <span>
            {row.hidden === 1 ? "1 unchanged line" : `${row.hidden.toLocaleString()} unchanged lines`}
          </span>
        )}
        {row.section && <code>{row.section}</code>}
      </div>
    );
  const { line } = row;
  const anchor = reviewAnchor(file, line, comparison);
  const key = anchor && reviewAnchorKey(anchor);
  const note = key ? noteProps.notes.get(key) : undefined;
  return (
    <>
      <button
        type="button"
        className={`change-line ${line.kind}`}
        title={commentable(file, line) ? "Comment on this line" : undefined}
        {...triggers({ file, line })}
        onClick={() => {
          if (!consumeHold()) comment(file, line);
        }}
      >
        <span className="change-number">{lineNumber(line)}</span>
        <span className="change-marker">
          {line.kind === "addition" ? "+" : line.kind === "deletion" ? "−" : " "}
        </span>
        <span className="change-text">
          <code dangerouslySetInnerHTML={{ __html: row.html }} />
          {row.hiddenCharacters > 0 && (
            <small> … {row.hiddenCharacters.toLocaleString()} more characters</small>
          )}
          {row.lacksFinalNewline && <small className="change-eof">No newline at end of file</small>}
        </span>
      </button>
      {key && note && <NoteEditor noteKey={key} note={note} {...noteProps} />}
    </>
  );
}

type NoteProps = {
  notes: ReadonlyMap<string, ReviewNote>;
  focusedNote: string | undefined;
  setFocusedNote(key: string | undefined): void;
  editNote(key: string, text: string): void;
  deleteNote(key: string): void;
};

function NoteEditor({
  noteKey,
  note,
  focusedNote,
  setFocusedNote,
  editNote,
  deleteNote,
}: NoteProps & { noteKey: string; note: ReviewNote }) {
  const field = useRef<HTMLTextAreaElement>(null);
  const focused = focusedNote === noteKey;
  useEffect(() => {
    if (focused && document.activeElement !== field.current) field.current?.focus();
  }, [focused]);
  return (
    <div className="review-note">
      <textarea
        ref={field}
        aria-label="Comment"
        placeholder="Comment"
        rows={2}
        maxLength={8192}
        value={note.text}
        onChange={(event) => editNote(noteKey, event.target.value)}
        onFocus={() => setFocusedNote(noteKey)}
        onBlur={() => {
          if (focused) setFocusedNote(undefined);
        }}
      />
      <button type="button" className="text-button" onClick={() => deleteNote(noteKey)}>
        <Trash2 size={14} />
        Delete
      </button>
    </div>
  );
}

function NotesOutside({ entries, ...noteProps }: NoteProps & { entries: readonly ReviewNote[] }) {
  return (
    <section className="review-notes-outside">
      <h3>Comments on Lines Not Shown</h3>
      {entries.map((note) => {
        const key = reviewAnchorKey(note.anchor);
        const { comparison, root, path, line, excerpt } = note.anchor;
        return (
          <div key={key}>
            <p className="subtle">
              {note.anchor.replyId ? "Reply edits" : comparison} ·{" "}
              {root.split("/").filter(Boolean).at(-1) ?? root} · {path}:{line}
              {note.anchor.editPosition && " · " + note.anchor.editPosition}
            </p>
            <code>{excerpt.trim()}</code>
            <NoteEditor noteKey={key} note={note} {...noteProps} />
          </div>
        );
      })}
    </section>
  );
}

function fileNotice(file: ChangeFile, preparation: PreparedFile) {
  if (file.omitted === "notRecorded") return "Diff unavailable";
  if (file.omitted === "fileTooLarge") return "This diff is too large to show.";
  if (file.omitted || preparation.overBudget)
    return "Not shown: the other files already fill this comparison.";
  if (preparation.binary) return "Binary file not shown.";
  if (preparation.conflict) return "Unresolved conflict. Resolve it to see its changes.";
  if (preparation.modeChange)
    return `File mode changed from ${preparation.modeChange.old} to ${preparation.modeChange.new}.`;
  const status = preparation.status;
  switch (status.kind) {
    case "renamed":
      return `Renamed from ${status.from} without changes.`;
    case "copied":
      return `Copied from ${status.from} without changes.`;
    case "added":
      return "Empty file.";
    case "deleted":
      return "Empty file deleted.";
    default:
      return "No content changes.";
  }
}
