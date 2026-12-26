import { Copy, Link, MessageSquareText, MoreHorizontal, Trash2 } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import {
  type DiffLine,
  lineNumber,
  type ReviewedFile,
  type ReviewNote,
  reviewAnchor,
  reviewAnchorKey,
} from "../../../workspace/conversation-changes";
import type { useContextMenu } from "../../design-system/context-menu";
import { MenuItem } from "../../design-system/menu";
import { useRun } from "../../workspace-context";
import type { PreparedFile, PreparedRow } from "./change-review-preparation";

export const lineStep = 2_000;

export type LineSubject = { file: ReviewedFile; line: DiffLine };
type LineTriggers = ReturnType<typeof useContextMenu<LineSubject>>["triggerProps"];

export function usePreparedFiles(files: readonly ReviewedFile[] | undefined) {
  const worker = useRef<Worker>(undefined);
  const sequence = useRef(0);
  const [state, setState] = useState<{
    source?: readonly ReviewedFile[];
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
    current.postMessage({ id, files: files.map(({ patch, path }) => ({ patch, path })) });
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
  triggers,
  consumeHold,
  ...noteProps
}: NoteProps & {
  file: ReviewedFile;
  row: PreparedRow;
  comment(file: ReviewedFile, line: DiffLine): void;
  triggers: LineTriggers;
  consumeHold(): boolean;
}) {
  if (row.kind === "gap")
    return (
      <div className="change-gap">
        <MoreHorizontal size={13} />
        <span>
          {row.hidden === 1 ? "1 unchanged line" : `${row.hidden.toLocaleString()} unchanged lines`}
        </span>
      </div>
    );
  const { line } = row;
  const key = reviewAnchorKey(reviewAnchor(file, line));
  const note = noteProps.notes.get(key);
  return (
    <>
      <button
        type="button"
        className={`change-line ${line.kind}`}
        title="Comment on this line"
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
          {line.lacksFinalNewline && <small className="change-eof">No newline at end of file</small>}
        </span>
      </button>
      {note && <NoteEditor noteKey={key} note={note} {...noteProps} />}
    </>
  );
}

export function LineActions({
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

const omissions = {
  tooLarge: "This file is too large to show.",
  reviewFull: "Not shown: the other files already fill this review.",
  expired: "This diff is no longer stored.",
};

export function fileNotice(file: ReviewedFile, { overBudget }: PreparedFile) {
  if (file.omitted) return omissions[file.omitted];
  if (overBudget) return omissions.reviewFull;
  if (!file.lines) return "Binary file not shown.";
  return file.kind === "deleted" ? "Empty file deleted." : "Empty file.";
}
