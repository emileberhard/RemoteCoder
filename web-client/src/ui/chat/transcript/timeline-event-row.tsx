import { ChevronDown, ChevronRight, CircleX } from "lucide-react";
import type { ReactNode } from "react";
import type { Row } from "../../../workspace/conversation-session";
import { formatDuration, type TimelineEvent } from "./timeline-event";

export function TimelineEventRow({
  row,
  event,
  icon,
  durationMs,
  openAgent,
  children,
}: {
  row: Row;
  event: TimelineEvent;
  icon: ReactNode;
  durationMs?: number | null;
  openAgent?: (threadId: string) => void;
  children?: ReactNode;
}) {
  const mark = event.failed ? <CircleX size={15} className="failure-mark" aria-label="Failed" /> : icon;
  const heading = (
    <>
      {mark}
      <span className="tool-title">{event.title}</span>
      {event.subtitle && <span className="tool-subtitle">{event.subtitle}</span>}
      {event.running && <span className="working-dot" />}
    </>
  );
  if (event.agentThreadId && openAgent) {
    const threadId = event.agentThreadId;
    return (
      <button
        type="button"
        className={`tool-row agent-link ${event.failed ? "failed" : ""}`}
        title="Open the agent's conversation"
        onClick={() => openAgent(threadId)}
      >
        {heading}
        <ChevronRight size={13} />
      </button>
    );
  }
  const longSubtitle = (event.subtitle?.length ?? 0) > 200;
  if (children === undefined && !event.details.length && !longSubtitle)
    return <div className={`tool-row static ${event.failed ? "failed" : ""}`}>{heading}</div>;
  const timestamp = row.entry.completedAtMs ?? row.entry.startedAtMs;
  const body =
    children ??
    (event.details.length ? (
      <dl className={`timeline-details ${event.details.length > 1 ? "labeled" : ""}`}>
        {event.details.map((detail) => (
          <div key={detail.label}>
            <dt>{detail.label.replaceAll("_", " ")}</dt>
            <dd>{detail.value}</dd>
          </div>
        ))}
      </dl>
    ) : (
      <p className="timeline-subtitle">{event.subtitle}</p>
    ));
  return (
    <details className={`tool-row ${event.failed ? "failed" : ""}`}>
      <summary>
        {heading}
        <ChevronDown size={13} />
      </summary>
      <div className="tool-content">
        {body}
        {(durationMs != null || timestamp != null) && (
          <p className="timeline-meta">
            {durationMs != null && <span>{formatDuration(durationMs)}</span>}
            {timestamp != null && (
              <time dateTime={new Date(timestamp).toISOString()}>
                {new Date(timestamp).toLocaleTimeString([], {
                  hour: "2-digit",
                  minute: "2-digit",
                  second: "2-digit",
                })}
              </time>
            )}
          </p>
        )}
      </div>
    </details>
  );
}
