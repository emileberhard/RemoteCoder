import { memo, useEffect, useMemo, useState, useSyncExternalStore } from "react";
import { addressKey, object } from "../../../protocol/boundary";
import {
  type ChangeFile,
  changeDetail,
  changeNotices,
  changesPillLabel,
  changesStartPoints,
  type DiffLine,
  diffLines,
  formatSinceTime,
  readChangeSummary,
  readConversationChanges,
  readNewestTurnId,
  reviewComment,
} from "../../../workspace/conversation-changes";
import type { ChangesView } from "../../../workspace/conversation-marks";
import type { Conversation, Row } from "../../../workspace/conversation-session";
import { userMessageText } from "../../../workspace/user-message-text";
import { condensedPath } from "../../../workspace/working-directory-path";
import { Dialog } from "../../design-system/dialog";
import { ReadStatus, useRead } from "../../remote-operations";
import { useRun, useWorkspace } from "../../workspace-context";

export const ChangesReview = memo(function ChangesReview({
  conversation,
  close,
}: {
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
  const savedView = useSyncExternalStore(
    workspace.subscribe,
    () => workspace.conversationMarks(address)?.marks?.threads[address.threadId]?.changesView,
  );
  const supportsViews = (schema ?? 0) >= 4;
  const [localView, setLocalView] = useState<ChangesView | null>(null);
  const view = supportsViews ? savedView : (localView ?? undefined);
  const identity = addressKey(address);
  const [transport] = useState(() => workspace.featureTransport(address));
  const cwd = conversation.header.cwd;
  const inventory = useRead(`${identity}:${cwd}:changes`, (signal) =>
    readChangeSummary(transport, address.threadId, cwd, undefined, signal),
  );
  const [selectedRoot, setSelectedRoot] = useState<string>();
  const directory = selectedRoot ?? inventory.value?.primary ?? cwd;
  const directories = [...new Set([...(inventory.value?.roots ?? []), cwd])];
  const effectiveView =
    !view && inventory.value?.sources[directory] === "uncommitted"
      ? { kind: "git" as const, source: "uncommitted" as const }
      : view;
  const read = useRead(JSON.stringify([identity, directory, effectiveView]), (signal) =>
    readConversationChanges(transport, address.threadId, directory, effectiveView, signal),
  );
  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const unsubscribe = transport.subscribe((frame) => {
      if (!["turn/completed", "item/completed"].includes(frame.method ?? "")) return;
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
  }, [transport, address.threadId, inventory.refresh, read.refresh]);
  const [selectedFile, setSelectedFile] = useState<string>();
  const [annotation, setAnnotation] = useState<{ file: ChangeFile; line: DiffLine; comparison: string }>();
  const [comment, setComment] = useState("");
  const result = read.value?.status === "ready" ? read.value : undefined;
  const fileKey = (file: ChangeFile, index: number) => JSON.stringify([file.root, file.path, index]);
  const selectedIndex = result?.files.findIndex((file, index) => fileKey(file, index) === selectedFile) ?? -1;
  const index = Math.max(0, selectedIndex);
  const file = result?.files[index];
  const lines = useMemo(() => (file ? diffLines(file.patch) : []), [file]);
  const [lineLimit, setLineLimit] = useState(2000);
  const mode = view?.kind === "git" ? view.source : (view?.kind ?? "branch");
  const rows = conversation.rows;
  const startPoints = useMemo(() => changesStartPoints(rows.flatMap(promptMessage)), [rows]);
  const since =
    result?.scope?.kind === "conversation" && result.scope.window.kind === "since"
      ? { atMs: result.scope.window.atMs ?? null }
      : undefined;
  const home = workspace.homePath(address.hostId);
  const displayPath = (path: string) => condensedPath(path, home);
  const select = (view: ChangesView | null) => {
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
    <Dialog title="Changes" close={close} wide>
      <div className="changes-review">
        <div className="panel-toolbar changes-toolbar">
          <label className="panel-fields">
            Compare
            <select
              value={mode}
              onChange={(event) => {
                const mode = event.target.value;
                if (mode === "branch") select(null);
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
                  <option value="lastTurn">Last Turn</option>
                  {view?.kind === "since" && <option value="since">{changesPillLabel(view, since)}</option>}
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
          <button
            type="button"
            onClick={() => {
              inventory.refresh();
              read.refresh();
            }}
          >
            Refresh
          </button>
        </div>
        <ReadStatus loading={read.loading} error={read.error} />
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
            <button type="button" onClick={() => select(null)}>
              Show Branch Changes
            </button>
          </div>
        )}
        {result && (
          <>
            <p className="subtle">
              {result.files.length
                ? `${result.label} · ${result.files.length} ${result.complete ? (result.files.length === 1 ? "file" : "files") : "loaded files"} · ${result.files.every((file) => file.hasLineCounts) ? `+${result.files.reduce((sum, file) => sum + file.additions, 0)} −${result.files.reduce((sum, file) => sum + file.deletions, 0)}` : "Line counts unavailable"}`
                : result.complete
                  ? "No changes"
                  : "Change coverage is incomplete"}
            </p>
            {result.files.length > 0 && (
              <label className="panel-fields changes-file">
                File
                <select
                  value={file ? fileKey(file, index) : ""}
                  onChange={(event) => {
                    setSelectedFile(event.target.value);
                    setLineLimit(2000);
                  }}
                >
                  {result.files.map((file, index) => (
                    <option key={fileKey(file, index)} value={fileKey(file, index)}>
                      {file.path ?? "Path unavailable"} ·{" "}
                      {file.hasLineCounts
                        ? `+${file.additions} −${file.deletions}`
                        : "Line counts unavailable"}
                    </option>
                  ))}
                </select>
              </label>
            )}
            {file?.omitted && (
              <p className="subtle">
                Patch omitted:{" "}
                {{
                  fileTooLarge: "file exceeds preview capacity",
                  responseBudget: "response capacity reached",
                }[file.omitted] ?? file.omitted}
                .
              </p>
            )}
            {file?.replacedInvalidUtf8 && <p className="subtle">Invalid UTF-8 was replaced in this patch.</p>}
            {file && (
              <div className="change-lines">
                {lines.slice(0, lineLimit).map((line) => (
                  <button
                    type="button"
                    key={line.offset}
                    className={`change-line ${line.kind}`}
                    disabled={
                      read.loading ||
                      !file.path ||
                      (line.kind === "deletion" ? line.oldNumber : line.newNumber) === undefined
                    }
                    title="Comment on this line"
                    onClick={() => {
                      if (getSelection()?.toString()) return;
                      setAnnotation({ file, line, comparison: result.comparison });
                      setComment("");
                    }}
                  >
                    <span>{line.oldNumber}</span>
                    <span>{line.newNumber}</span>
                    <code>
                      {line.kind === "addition"
                        ? "+"
                        : line.kind === "deletion"
                          ? "-"
                          : line.kind === "context"
                            ? " "
                            : ""}
                      {line.text}
                    </code>
                  </button>
                ))}
              </div>
            )}
            {file && (
              <button type="button" onClick={() => run(() => navigator.clipboard.writeText(file.patch))}>
                Copy patch
              </button>
            )}
            {lineLimit === 20000 && lines.length > lineLimit && (
              <p className="subtle">
                The preview reached its line limit. Copy the patch to read the remaining lines.
              </p>
            )}
            {lines.length > lineLimit && lineLimit < 20000 && (
              <button type="button" onClick={() => setLineLimit(Math.min(20000, lineLimit + 2000))}>
                Show more lines
              </button>
            )}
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
        {annotation && (
          <form
            className="panel-form review-comment"
            onSubmit={(event) => {
              event.preventDefault();
              run(() => {
                workspace.appendReviewComment(
                  address,
                  reviewComment(annotation.file, annotation.line, annotation.comparison, comment),
                );
                setAnnotation(undefined);
                setComment("");
              });
            }}
          >
            <p>
              {annotation.file.path}:{annotation.line.newNumber ?? annotation.line.oldNumber}
            </p>
            <label>
              Review comment
              <textarea
                value={comment}
                maxLength={8192}
                onChange={(event) => setComment(event.target.value)}
                autoFocus
              />
            </label>
            <div className="panel-actions">
              <button type="submit" disabled={!comment.trim()}>
                Add to message
              </button>
              <button type="button" onClick={() => setAnnotation(undefined)}>
                Cancel
              </button>
            </div>
          </form>
        )}
      </div>
    </Dialog>
  );
});

function promptMessage(row: Row) {
  const item = row.entry.item;
  if (item.type !== "userMessage" || row.steer) return [];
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
