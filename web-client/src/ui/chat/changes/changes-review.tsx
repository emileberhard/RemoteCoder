import {
  ChevronRight,
  ChevronsDownUp,
  ChevronsUpDown,
  Copy,
  FileText,
  Link,
  MessageSquareText,
  MoreHorizontal,
  RotateCw,
  Trash2,
} from "lucide-react";
import { memo, useEffect, useRef, useState } from "react";
import { addressKey } from "../../../protocol/boundary";
import {
  type ChangeFootprint,
  type FootprintFile,
  fileCount,
  newestTurnEdits,
} from "../../../workspace/change-footprint";
import {
  type DiffLine,
  type EditsReview,
  lineNumber,
  type ReviewedFile,
  type ReviewNote,
  readEdits,
  reviewAnchor,
  reviewAnchorKey,
  reviewCommentsPrompt,
  reviewLines,
} from "../../../workspace/conversation-changes";
import type { Conversation } from "../../../workspace/conversation-session";
import { condensedPath } from "../../../workspace/working-directory-path";
import { ContextMenu, useContextMenu } from "../../design-system/context-menu";
import { Dialog } from "../../design-system/dialog";
import { IconButton } from "../../design-system/icon-button";
import { Menu, MenuItem } from "../../design-system/menu";
import { ReadStatus, useRead } from "../../remote-operations";
import { useRun, useWorkspace } from "../../workspace-context";
import { ChangeKindBadge, LineTotals } from "../transcript/change-footprint";
import type { PreparedFile } from "./change-review-preparation";
import {
  ChangeRow,
  fileNotice,
  type LineSubject,
  NoteEditor,
  type NoteProps,
  usePreparedFiles,
} from "./change-rows";
import { ChangedFile, ChangedFileHeading } from "./changed-file";

const lineStep = 2_000;
const scopes = { turn: "This Turn", chat: "Whole Chat" } as const;

export type TurnReview = Readonly<{ footprint: ChangeFootprint; file?: FootprintFile }>;

export const ChangesReview = memo(function ChangesReview({
  conversation,
  close,
  turn,
  show,
}: {
  turn?: TurnReview;
  show(file?: FootprintFile): void;
  conversation: Conversation;
  close(): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const { address } = conversation;
  const [transport] = useState(() => workspace.featureTransport(address));
  const [turnId] = useState(() => turn?.footprint.turnId ?? newestTurnEdits(conversation)?.turnId);
  const [scope, setScope] = useState<keyof typeof scopes>(turnId ? "turn" : "chat");
  const reviewedTurn = scope === "turn" ? turnId : undefined;
  const read = useRead(JSON.stringify([addressKey(address), "edits", reviewedTurn]), (signal) =>
    readEdits(transport, address.threadId, reviewedTurn, signal),
  );
  const [collapsed, setCollapsed] = useState<ReadonlySet<string>>(new Set());
  const [notes, setNotes] = useState<ReadonlyMap<string, ReviewNote>>(
    () => new Map(workspace.keptReviewNotes(address).map((note) => [reviewAnchorKey(note.anchor), note])),
  );
  const [focusedNote, setFocusedNote] = useState<string>();
  useEffect(() => workspace.keepReviewNotes(address, [...notes.values()]), [workspace, address, notes]);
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
  const noteProps = { notes, focusedNote, setFocusedNote, editNote, deleteNote };
  const written = [...notes.values()].filter((note) => note.text.trim());
  const review = read.value;
  const prepared = usePreparedFiles(review?.files);
  const lineMenu = useContextMenu<LineSubject>();
  const [lineLimit, setLineLimit] = useState(lineStep);
  const comment = (file: ReviewedFile, line: DiffLine) => {
    if (getSelection()?.toString()) return;
    const anchor = reviewAnchor(file, line);
    const key = reviewAnchorKey(anchor);
    setNotes((previous) => (previous.has(key) ? previous : new Map(previous).set(key, { anchor, text: "" })));
    setFocusedNote(key);
  };
  const addComments = () =>
    run(() => {
      const prompt = reviewCommentsPrompt(written);
      if (!prompt) return;
      workspace.appendReviewComment(address, prompt);
      workspace.keepReviewNotes(address, []);
      close();
    });
  if (turn?.file) {
    const { file, footprint } = turn;
    const index = review?.files.findIndex(({ key }) => key === file.key) ?? -1;
    return (
      <Dialog title={file.name} heading={<ChangedFileHeading file={file} />} close={close} wide>
        <ChangedFile
          key={file.key}
          footprint={footprint}
          file={file}
          change={review?.files[index]}
          preparation={prepared.files?.[index]}
          loading={!review && !read.error}
          error={read.error ?? prepared.error}
          retry={read.refresh}
          show={show}
          comment={comment}
          written={written.length}
          addComments={addComments}
          {...noteProps}
        />
      </Dialog>
    );
  }
  const home = workspace.homePath(address.hostId);
  const lines = review && reviewLines(review);
  const shownNotes = new Set<string>();
  let remaining = lineLimit;
  let hidden = 0;
  const sections = review?.files.map((file, index) => {
    const preparation = prepared.files?.[index];
    const folded = collapsed.has(file.key);
    const rows = folded ? [] : (preparation?.rows ?? []);
    const shown = rows.slice(0, remaining);
    remaining -= shown.length;
    hidden += rows.length - shown.length;
    for (const row of shown)
      if (row.kind === "line") shownNotes.add(reviewAnchorKey(reviewAnchor(file, row.line)));
    return (
      <ChangeFileSection
        key={file.key}
        file={file}
        preparation={preparation}
        checkout={
          review.files[index - 1]?.checkout === file.checkout ? undefined : condensedPath(file.checkout, home)
        }
        collapsed={folded}
        shownRows={shown.length}
        showLines={() => setLineLimit((limit) => limit + lineStep)}
        toggle={() =>
          setCollapsed((previous) => {
            const next = new Set(previous);
            if (!next.delete(file.key)) next.add(file.key);
            return next;
          })
        }
        setAllCollapsed={(all) => setCollapsed(new Set(all ? review.files.map(({ key }) => key) : []))}
        comment={comment}
        lineTriggers={lineMenu.triggerProps}
        consumeHold={lineMenu.consumeHold}
        {...noteProps}
      />
    );
  });
  const outside = [...notes.entries()].filter(([key]) => !shownNotes.has(key)).map(([, note]) => note);
  const notice = review && reviewNotice(review);
  return (
    <Dialog title="Changes" close={close} wide>
      <div className="changes-review">
        <div className="panel-toolbar changes-toolbar">
          {turnId && (
            <fieldset className="changes-scopes" aria-label="Changes from">
              {(["turn", "chat"] as const).map((choice) => (
                <button
                  type="button"
                  key={choice}
                  aria-pressed={scope === choice}
                  onClick={() => setScope(choice)}
                >
                  {scopes[choice]}
                </button>
              ))}
            </fieldset>
          )}
          {review && (review.files.length > 0 || review.unlistedFiles > 0) && (
            <span className="changes-summary">
              {fileCount(review.files.length + review.unlistedFiles)}
              {lines && <LineTotals lines={lines} />}
            </span>
          )}
          <IconButton label="Refresh" disabled={read.loading} onClick={read.refresh}>
            <RotateCw size={16} />
          </IconButton>
        </div>
        <ReadStatus
          loading={read.loading && !review}
          error={
            review && read.error
              ? `Couldn’t refresh · ${new Intl.DateTimeFormat(undefined, { timeStyle: "short" }).format(review.capturedAtMs)}`
              : read.error
          }
        />
        {prepared.error && <p className="inline-error">{prepared.error}</p>}
        {review && !review.files.length && !review.unlistedFiles && (
          <EmptyReview complete={review.complete} scope={scope} />
        )}
        {sections && sections.length > 0 && (
          <div className="change-files">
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
          </div>
        )}
        {outside.length > 0 && <NotesOutside entries={outside} {...noteProps} />}
        {notice && <p className="changes-notice">{notice}</p>}
        <ContextMenu surface={lineMenu.surface}>
          {lineMenu.subject && <LineActions {...lineMenu.subject} comment={comment} />}
        </ContextMenu>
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
          <button type="button" className="primary" onClick={addComments}>
            <MessageSquareText size={16} />
            {written.length === 1 ? "Add Comment to Message" : `Add ${written.length} Comments to Message`}
          </button>
        </div>
      )}
    </Dialog>
  );
});

function reviewNotice({ unlistedFiles, complete, files }: EditsReview) {
  if (unlistedFiles === 1) return "1 more file isn’t shown.";
  if (unlistedFiles) return `${unlistedFiles} more files aren’t shown.`;
  return complete || !files.length ? undefined : "Some changes couldn’t be counted.";
}

function EmptyReview({ complete, scope }: { complete: boolean; scope: keyof typeof scopes }) {
  const [title, description] = !complete
    ? ["Changes Not Counted", "Some files changed but couldn’t be counted."]
    : scope === "chat"
      ? ["No Changes", "This chat hasn’t changed any files."]
      : ["No Net Changes", "This turn’s edits cancel each other out."];
  return (
    <div className="changes-message" role="status">
      <h3>{title}</h3>
      <p>{description}</p>
    </div>
  );
}

function LineActions({
  file,
  line,
  comment,
}: LineSubject & { comment(file: ReviewedFile, line: DiffLine): void }) {
  const run = useRun();
  const copy = (text: string) => run(() => navigator.clipboard.writeText(text));
  return (
    <>
      <MenuItem icon={<MessageSquareText size={16} />} onSelect={() => comment(file, line)}>
        Comment
      </MenuItem>
      <MenuItem icon={<Copy size={16} />} onSelect={() => copy(line.text)}>
        Copy Line
      </MenuItem>
      <MenuItem icon={<Link size={16} />} onSelect={() => copy(`${file.path}:${lineNumber(line)}`)}>
        Copy Location
      </MenuItem>
    </>
  );
}

const ChangeFileSection = memo(function ChangeFileSection({
  file,
  preparation,
  checkout,
  collapsed,
  shownRows,
  showLines,
  toggle,
  setAllCollapsed,
  comment,
  lineTriggers,
  consumeHold,
  ...noteProps
}: NoteProps & {
  file: ReviewedFile;
  preparation: PreparedFile | undefined;
  checkout: string | undefined;
  collapsed: boolean;
  shownRows: number;
  showLines(): void;
  toggle(): void;
  setAllCollapsed(collapsed: boolean): void;
  comment(file: ReviewedFile, line: DiffLine): void;
  lineTriggers: ReturnType<typeof useContextMenu<LineSubject>>["triggerProps"];
  consumeHold(): boolean;
}) {
  const run = useRun();
  const { path } = file;
  const slash = path.lastIndexOf("/");
  const rows = preparation?.rows.slice(0, shownRows) ?? [];
  const noteCount = [...noteProps.notes.values()].filter(
    ({ anchor }) => anchor.checkout === file.checkout && anchor.path === path,
  ).length;
  const digits = String(
    Math.max(0, ...rows.map((row) => (row.kind === "line" ? (lineNumber(row.line) ?? 0) : 0))),
  ).length;
  return (
    <section className="change-file">
      {checkout && <p className="change-root">{checkout}</p>}
      <header className="change-file-header">
        <button
          type="button"
          className="change-file-toggle"
          aria-expanded={!collapsed}
          title={file.kind}
          onClick={toggle}
        >
          <ChevronRight size={14} className="change-chevron" />
          <ChangeKindBadge kind={file.kind} />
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
          {file.lines && <LineTotals lines={file.lines} />}
        </button>
        <Menu label="File actions" icon={<MoreHorizontal size={16} />}>
          <MenuItem icon={<Copy size={16} />} onSelect={() => run(() => navigator.clipboard.writeText(path))}>
            Copy Path
          </MenuItem>
          {file.patch && (
            <MenuItem
              icon={<FileText size={16} />}
              onSelect={() => run(() => navigator.clipboard.writeText(file.patch))}
            >
              Copy Patch
            </MenuItem>
          )}
          <MenuItem icon={<ChevronsDownUp size={16} />} onSelect={() => setAllCollapsed(true)}>
            Collapse All Files
          </MenuItem>
          <MenuItem icon={<ChevronsUpDown size={16} />} onSelect={() => setAllCollapsed(false)}>
            Expand All Files
          </MenuItem>
        </Menu>
      </header>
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

function NotesOutside({ entries, ...noteProps }: NoteProps & { entries: readonly ReviewNote[] }) {
  return (
    <section className="review-notes-outside">
      <h3>Comments on Lines Not Shown</h3>
      {entries.map((note) => {
        const key = reviewAnchorKey(note.anchor);
        const { checkout, path, line, excerpt } = note.anchor;
        return (
          <div key={key}>
            <p className="subtle">
              {checkout.split("/").filter(Boolean).at(-1) ?? checkout} · {path}:{line}
            </p>
            <code>{excerpt.trim()}</code>
            <NoteEditor noteKey={key} note={note} {...noteProps} />
          </div>
        );
      })}
    </section>
  );
}
