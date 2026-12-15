import { ChevronRight } from "lucide-react";
import { type ReactNode, useState } from "react";
import type { Row } from "../../../workspace/conversation-session";
import { editTitle, timelineEvent } from "./timeline-event";

export function timelineLabel(rows: Row[]) {
  const started = Math.min(...rows.map((row) => row.entry.startedAtMs ?? Number.POSITIVE_INFINITY));
  const completed = Math.max(...rows.map((row) => row.entry.completedAtMs ?? Number.NEGATIVE_INFINITY));
  const seconds = Math.round((completed - started) / 1000);
  if (Number.isFinite(seconds) && seconds >= 1) {
    const minutes = Math.floor(seconds / 60);
    return `Thought for ${minutes ? `${minutes}m ${seconds % 60}s` : `${seconds}s`}`;
  }
  return rows.length === 1 ? "Thought through 1 action" : `Thought through ${rows.length} actions`;
}
type FileItem = Extract<Row["entry"]["item"], { type: "fileChange" }>;

export function unresolvedEdits(rows: Row[]) {
  const resolved = new Set<string>();
  const failed = new Map<Row, string>();
  for (let i = rows.length - 1; i >= 0; i--) {
    const row = rows[i];
    if (!row) continue;
    const { turnId, item } = row.entry;
    if (item.type !== "fileChange") continue;
    if (item.status === "completed") {
      for (const change of item.changes) resolved.add(turnId + "\0" + change.path);
    } else if (item.status === "failed" || item.status === "declined") {
      const changes = item.changes.filter((change) => !resolved.has(turnId + "\0" + change.path));
      if (!item.changes.length || changes.length) failed.set(row, editTitle({ ...item, changes }));
    }
  }
  return failed;
}

export function editHeading(rows: Row[], live: boolean, failed: ReadonlyMap<Row, string>) {
  const written = new Set<string>();
  const writing = new Map<string, FileItem["changes"][number]>();
  let active: FileItem | undefined;
  let failure: string | undefined;
  for (const row of rows) {
    const item = row.entry.item;
    if (item.type !== "fileChange") continue;
    if (item.status === "completed") for (const file of item.changes) written.add(file.path);
    else if (item.status === "inProgress") {
      active = item;
      for (const file of item.changes) writing.set(file.path, file);
    } else failure = failed.get(row) ?? failure;
  }
  if (live && active) return editTitle({ ...active, changes: [...writing.values()] });
  if (failure) return failure;
  if (live && written.size)
    return "Thinking · " + written.size + (written.size === 1 ? " file edited" : " files edited");
}
export function Timeline({
  rows,
  live,
  renderRow,
  failures,
}: {
  failures: ReadonlyMap<Row, string>;
  rows: Row[];
  live: boolean;
  renderRow(row: Row): ReactNode;
}) {
  const [expanded, setExpanded] = useState(false);
  const heading = editHeading(rows, live, failures);
  return (
    <section className={`timeline ${expanded ? "expanded" : ""}`}>
      <button
        type="button"
        className="timeline-header"
        aria-expanded={expanded}
        disabled={!rows.length}
        onClick={() => setExpanded(!expanded)}
      >
        {live ? (
          <span className="thinking-label">
            {heading ?? "Thinking"}
            <span className="thinking-dots" aria-hidden="true">
              <i />
              <i />
              <i />
            </span>
          </span>
        ) : (
          <span>{heading ?? timelineLabel(rows)}</span>
        )}
        <ChevronRight size={14} strokeWidth={2.4} />
      </button>
      {expanded && (
        <ol className="timeline-events">
          {rows.map((row) => (
            <li
              key={row.entry.item.id}
              className={`timeline-event ${timelineEvent(row.entry.item)?.failed ? "failed" : ""}`}
            >
              {renderRow(row)}
            </li>
          ))}
        </ol>
      )}
    </section>
  );
}
