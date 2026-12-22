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
export type PhotoOccurrence = Readonly<{ id: string; itemId: string; media: ToolMedia }>;
export type PhotoGroup = Readonly<{ id: string; turnId: string; photos: readonly PhotoOccurrence[] }>;
export type Segment =
  | { kind: "row"; row: Row; reply: boolean; visual?: PlacedVisual; placements?: Map<number, PlacedVisual> }
  | { kind: "photos"; group: PhotoGroup }
  | { kind: "file"; id: string; row: Row; media: ToolMedia }
  | { kind: "timeline"; rows: Row[]; live: boolean };
export function isTimelineEvent(row: Row) {
  const item = row.entry.item;
  if (narrativeTypes.has(item.type)) return false;
  if (item.type === "reasoning") return [...item.summary, ...item.content].some((text) => text.trim());
  if (item.type === "hookPrompt") return item.fragments.some((fragment) => fragment.text.trim());
  return true;
}
export const segmentTurn = (segment: Segment) =>
  segment.kind === "timeline"
    ? segment.rows.at(-1)?.entry.turnId
    : segment.kind === "photos"
      ? segment.group.turnId
      : segment.row.entry.turnId;
export const photoGroupAnchor = (group: PhotoGroup) => `photos-${group.id}`;
export function segmentAnchor(segments: readonly Segment[], itemId: string) {
  for (const segment of segments)
    if (segment.kind === "photos" && segment.group.photos.some((photo) => photo.itemId === itemId))
      return photoGroupAnchor(segment.group);
  for (const segment of segments)
    if (segment.kind === "timeline" && segment.rows.some((row) => row.entry.item.id === itemId))
      return segment.rows[0]?.entry.item.id;
  return itemId;
}
function itemMedia(row: Row): ToolMedia[] | undefined {
  const item = row.entry.item;
  if (item.type === "imageView") {
    const name = item.path.split("/").at(-1);
    return item.rcMedia?.length
      ? item.rcMedia.map((media) => ({ ...media, name: media.name ?? name }))
      : [{ path: item.path, mimeType: "image/*", name }];
  }
  if ((item.type === "mcpToolCall" || item.type === "dynamicToolCall") && item.rcMedia?.length)
    return item.rcMedia.map((media) => ({ ...media, name: media.name ?? item.tool }));
  return undefined;
}
export function timelineSegments(rows: Row[], turnActive: boolean): Segment[] {
  const segments: Segment[] = [];
  const latestOverall = new Map<string, Row>();
  const latestPublications = new Map<string, Map<string, Row>>();
  const lastCompactionByTurn = new Map<string, Row>();
  for (const row of rows) {
    if (row.entry.item.type === "contextCompaction") lastCompactionByTurn.set(row.entry.turnId, row);
    const visual = publishedVisual(row.entry.item);
    if (!visual) continue;
    const latest = latestPublications.get(row.entry.turnId) ?? new Map<string, Row>();
    latest.set(visual.title, row);
    latestPublications.set(row.entry.turnId, latest);
    latestOverall.set(visual.title, row);
  }
  const pending = new Map<string, Map<string, PlacedVisual>>();
  const steers: Row[] = [];
  let boundary: { turnId: string; key: string } | undefined;
  let run: { id: string; turnId: string; photos: PhotoOccurrence[] } | undefined;
  const flushRun = () => {
    if (!run) return;
    segments.push({ kind: "photos", group: run });
    boundary = { turnId: run.turnId, key: run.photos.at(-1)?.id ?? run.id };
    run = undefined;
  };
  const flushSteers = () => {
    for (const row of steers.splice(0)) segments.push({ kind: "row", row, reply: false });
  };
  const appendMedia = (row: Row, media: ToolMedia[]) => {
    const { turnId } = row.entry;
    media.forEach((value, index) => {
      const id = `${row.entry.item.id}:${index}`;
      if (!value.mimeType.startsWith("image/")) {
        flushRun();
        segments.push({ kind: "file", id, row, media: value });
        boundary = { turnId, key: id };
        return;
      }
      run ??= { id: `${turnId}:${boundary?.turnId === turnId ? boundary.key : "start"}`, turnId, photos: [] };
      run.photos.push({ id, itemId: row.entry.item.id, media: value });
    });
  };
  for (const row of rows) {
    const item = row.entry.item;
    if (
      item.type === "contextCompaction" &&
      row.entry.isComplete === false &&
      lastCompactionByTurn.get(row.entry.turnId) !== row
    )
      continue;
    if ((item.type === "reasoning" || item.type === "hookPrompt") && !isTimelineEvent(row)) continue;
    if (item.type === "agentMessage" && !item.questions && !item.text.trim()) continue;
    if (run && run.turnId !== row.entry.turnId) flushRun();
    if (steers[0] && steers[0].entry.turnId !== row.entry.turnId) flushSteers();
    if (row.steer) {
      steers.push(row);
      continue;
    }
    const media = itemMedia(row);
    if (item.type === "imageView") {
      if (media) appendMedia(row, media);
      continue;
    }
    const visual = publishedVisual(item);
    const latest = visual && latestPublications.get(row.entry.turnId)?.get(visual.title) === row;
    const standalone = latest && !visual.marker;
    if (standalone || !media?.[0]?.mimeType.startsWith("image/")) flushRun();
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
    } else if (last?.kind === "timeline" && last.rows.at(-1)?.entry.turnId === row.entry.turnId)
      last.rows.push(row);
    else segments.push({ kind: "timeline", rows: [row], live: false });
    if (visual && latest) {
      const placed = { ...visual, earlier: latestOverall.get(visual.title) !== row };
      if (visual.marker) {
        const markers = pending.get(row.entry.turnId) ?? new Map<string, PlacedVisual>();
        markers.set(visual.marker, placed);
        pending.set(row.entry.turnId, markers);
      } else segments.push({ kind: "row", row, reply: false, visual: placed });
    }
    if (standalone || !isTimelineEvent(row)) boundary = { turnId: row.entry.turnId, key: item.id };
    if (media) appendMedia(row, media);
  }
  flushRun();
  const last = segments.at(-1);
  if (turnActive && last?.kind === "timeline") last.live = true;
  else if (turnActive) segments.push({ kind: "timeline", rows: [], live: true });
  flushSteers();
  const turnEnds = new Map(
    segments.flatMap((segment, index) => {
      const turnId = isUserRow(segment) ? undefined : segmentTurn(segment);
      return turnId ? [[turnId, index] as const] : [];
    }),
  );
  segments.forEach((segment, index) => {
    const next = segments[index + 1];
    if (segment.kind === "row" && segment.row.entry.item.type === "agentMessage")
      segment.reply = (!next || isUserRow(next)) && turnEnds.get(segment.row.entry.turnId) === index;
  });
  return segments;
}

const isUserRow = (segment: Segment) =>
  segment.kind === "row" && segment.row.entry.item.type === "userMessage";
