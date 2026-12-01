import { ArrowUpRight, SquareStack } from "lucide-react";
import type { RefObject } from "react";
import { publishedVisual } from "../../../protocol/boundary";
import type { Row } from "../../../workspace/conversation-session";

export type VisualCatalogEntry = {
  title: string;
  latestItemId: string;
  latestDigest: string;
  versionCount: number;
};

export type VisualCatalog = {
  visuals: VisualCatalogEntry[];
  isComplete: boolean;
};

export function buildVisualCatalog(rows: readonly Row[], isComplete: boolean): VisualCatalog {
  const counts = new Map<string, number>();
  const latest = new Map<string, { itemId: string; digest: string }>();
  for (const row of rows) {
    const visual = publishedVisual(row.entry.item);
    if (!visual) continue;
    counts.set(visual.title, (counts.get(visual.title) ?? 0) + 1);
    latest.delete(visual.title);
    latest.set(visual.title, { itemId: row.entry.item.id, digest: visual.digest });
  }
  const visuals = [...latest.entries()].reverse().map(([title, info]) => ({
    title,
    latestItemId: info.itemId,
    latestDigest: info.digest,
    versionCount: counts.get(title) ?? 1,
  }));
  return { visuals, isComplete };
}

export function VisualsPill({
  catalog,
  popoverId,
  triggerRef,
  expanded,
}: {
  catalog: VisualCatalog;
  popoverId: string;
  triggerRef: RefObject<HTMLButtonElement | null>;
  expanded: boolean;
}) {
  const count = catalog.visuals.length;
  const label = catalog.isComplete
    ? count === 1
      ? "1 visual"
      : `${count} visuals`
    : count === 1
      ? "At least 1 visual"
      : `At least ${count} visuals`;
  return (
    <button
      ref={triggerRef}
      type="button"
      className={`status-pill ${expanded ? "expanded" : ""}`}
      popoverTarget={popoverId}
      aria-label={label}
      aria-expanded={expanded}
      aria-haspopup="dialog"
      data-testid="open-visuals"
    >
      <SquareStack size={14} aria-hidden="true" />
      <span className="status-pill-count">
        {count}
        {catalog.isComplete ? "" : "+"}
      </span>
    </button>
  );
}

export function VisualList({
  catalog,
  onSelect,
}: {
  catalog: VisualCatalog;
  onSelect(itemId: string): void;
}) {
  return (
    <>
      {catalog.visuals.map((visual) => (
        <button
          key={visual.title}
          type="button"
          className="visual-row"
          onClick={() => onSelect(visual.latestItemId)}
        >
          <SquareStack size={16} className="visual-row-icon" aria-hidden="true" />
          <span className="visual-row-body">
            <span className="visual-row-title">{visual.title}</span>
            {visual.versionCount > 1 && (
              <span className="visual-row-versions">
                {visual.versionCount}
                {catalog.isComplete ? "" : "+"} versions
              </span>
            )}
          </span>
          <ArrowUpRight size={14} className="roster-row-chevron" aria-hidden="true" />
        </button>
      ))}
    </>
  );
}
