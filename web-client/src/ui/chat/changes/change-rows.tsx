import { MoreHorizontal, Trash2 } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import {
  type ChangeFile,
  type DiffLine,
  type ReviewNote,
  reviewAnchor,
  reviewAnchorKey,
} from "../../../workspace/conversation-changes";
import type { useContextMenu } from "../../design-system/context-menu";
import type { PreparedFile, PreparedRow } from "./change-review-preparation";

export const lineNumber = (line: DiffLine) => (line.kind === "deletion" ? line.oldNumber : line.newNumber);
export const commentable = (file: ChangeFile, line: DiffLine) =>
  Boolean(file.path) && line.kind !== "header" && lineNumber(line) !== undefined;

export function usePreparedFiles(files: readonly ChangeFile[] | undefined) {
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

export function ChangeRow({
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

export type NoteProps = {
  notes: ReadonlyMap<string, ReviewNote>;
  focusedNote: string | undefined;
  setFocusedNote(key: string | undefined): void;
  editNote(key: string, text: string): void;
  deleteNote(key: string): void;
};

export function NoteEditor({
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

export function fileNotice(file: ChangeFile, preparation: PreparedFile) {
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
