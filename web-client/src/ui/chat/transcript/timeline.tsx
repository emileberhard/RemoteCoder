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
function editHeading(rows: Row[], live: boolean) {
  const written = new Set<string>();
  const writing = [];
  let failure: string | undefined;
  for (const {
    entry: { item },
  } of rows) {
    if (item.type !== "fileChange") continue;
    if (item.status === "completed") for (const file of item.changes) written.add(file.path);
    else if (item.status === "inProgress") writing.push(item);
    else failure = editTitle(item);
  }
  if (live && writing.length === 1 && writing[0]) return editTitle(writing[0]);
  if (live && writing.length)
    return `Editing ${writing.reduce((n, item) => n + item.changes.length, 0)} files`;
  if (!written.size) return failure;
  if (live) return `Thinking · ${written.size}${written.size === 1 ? " file edited" : " files edited"}`;
}
export function Timeline({
  rows,
  live,
  renderRow,
}: {
  rows: Row[];
  live: boolean;
  renderRow(row: Row): ReactNode;
}) {
  const [expanded, setExpanded] = useState(false);
  const heading = editHeading(rows, live);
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
