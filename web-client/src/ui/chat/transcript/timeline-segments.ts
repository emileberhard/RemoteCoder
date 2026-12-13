import { publishedVisual, type ToolMedia, type VisualPublication } from "../../../protocol/boundary";
import type { Row } from "../../../workspace/conversation-session";

const narrativeTypes = new Set([
  "userMessage",
  "agentMessage",
  "plan",
  "contextCompaction",
  "imageGeneration",
]);
export type PlacedVisual = VisualPublication & { earlier: boolean };
export type Segment =
  | { kind: "row"; row: Row; reply: boolean; visual?: PlacedVisual; placements?: Map<number, PlacedVisual> }
  | { kind: "media"; row: Row; media: ToolMedia[] }
  | { kind: "timeline"; rows: Row[]; live: boolean };
export function isTimelineEvent(row: Row) {
  const item = row.entry.item;
  if (narrativeTypes.has(item.type)) return false;
  if (item.type === "reasoning") return [...item.summary, ...item.content].some((text) => text.trim());
  if (item.type === "hookPrompt") return item.fragments.some((fragment) => fragment.text.trim());
  return true;
}
export function timelineSegments(rows: Row[], turnActive: boolean): Segment[] {
  const segments: Segment[] = [];
  const latestOverall = new Map<string, Row>();
  const latestPublications = new Map<string, Map<string, Row>>();
  for (const row of rows) {
    const visual = publishedVisual(row.entry.item);
    if (!visual) continue;
    const latest = latestPublications.get(row.entry.turnId) ?? new Map<string, Row>();
    latest.set(visual.title, row);
    latestPublications.set(row.entry.turnId, latest);
    latestOverall.set(visual.title, row);
  }
  const pending = new Map<string, Map<string, PlacedVisual>>();
  const steers: Row[] = [];
  const flushSteers = () => {
    for (const row of steers.splice(0)) segments.push({ kind: "row", row, reply: false });
  };
  for (const row of rows) {
    if (row.entry.item.type === "reasoning" && !isTimelineEvent(row)) continue;
    if (steers[0] && steers[0].entry.turnId !== row.entry.turnId) flushSteers();
    if (row.steer) {
      steers.push(row);
      continue;
    }
    const item = row.entry.item;
    if (item.type === "imageView") {
      segments.push({
        kind: "media",
        row,
        media: item.rcMedia?.length
          ? item.rcMedia.map((media) => ({ ...media, name: media.name ?? item.path.split("/").at(-1) }))
          : [{ path: item.path, mimeType: "image/*", name: item.path.split("/").at(-1) }],
      });
      continue;
    }
    const last = segments.at(-1);
    if (!isTimelineEvent(row)) {
      const segment: Segment = { kind: "row", row, reply: false };
      const markers = pending.get(row.entry.turnId);
      if (item.type === "agentMessage" && markers?.size) {
        row.markdown?.blocks.forEach((block, index) => {
          if (typeof block === "string") return;
          const visual = markers.get(block.marker);
          if (!visual) return;
          segment.placements ??= new Map();
          segment.placements.set(index, visual);
          markers.delete(block.marker);
        });
      }
      segments.push(segment);
    } else if (last?.kind === "timeline") last.rows.push(row);
    else segments.push({ kind: "timeline", rows: [row], live: false });
    const visual = publishedVisual(row.entry.item);
    if (visual && latestPublications.get(row.entry.turnId)?.get(visual.title) === row) {
      const placed = { ...visual, earlier: latestOverall.get(visual.title) !== row };
      if (visual.marker) {
        const markers = pending.get(row.entry.turnId) ?? new Map<string, PlacedVisual>();
        markers.set(visual.marker, placed);
        pending.set(row.entry.turnId, markers);
      } else segments.push({ kind: "row", row, reply: false, visual: placed });
    }
    if ((item.type === "mcpToolCall" || item.type === "dynamicToolCall") && item.rcMedia?.length)
      segments.push({
        kind: "media",
        row,
        media: item.rcMedia.map((media) => ({ ...media, name: media.name ?? item.tool })),
      });
  }
  const last = segments.at(-1);
  if (turnActive && last?.kind === "timeline") last.live = true;
  else if (turnActive) segments.push({ kind: "timeline", rows: [], live: true });
  flushSteers();
  segments.forEach((segment, index) => {
    const next = segments[index + 1];
    if (segment.kind === "row" && segment.row.entry.item.type === "agentMessage")
      segment.reply = !next || (next.kind === "row" && next.row.entry.item.type === "userMessage");
  });
  return segments;
}
