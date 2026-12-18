import type { ShellChange } from "../protocol/boundary";
import { changeTotals, type DiffLine, diffLines } from "./conversation-changes";
import type { Conversation, Row } from "./conversation-session";
import { userMessageText } from "./user-message-text";

type Change = ShellChange;
export type ReplyReview = {
  turnId: string;
  title: string;
  date?: number;
  path?: string;
  later: ReadonlyMap<string, number>;
};

function preview(change: Change) {
  const clipped = change.rcPreviewOmitted === true || (change.diff?.length ?? 0) >= 2400;
  const raw = change.diff?.slice(0, 2400) ?? "";
  const kind = change.kind?.type;
  const content = raw.split("\n");
  if (content.at(-1) === "") content.pop();
  const lines =
    kind === "add" || kind === "delete"
      ? content.map(
          (text, index): DiffLine => ({
            offset: index,
            text,
            kind: kind === "add" ? "addition" : "deletion",
            ...(kind === "add" ? { newNumber: index + 1 } : { oldNumber: index + 1 }),
          }),
        )
      : diffLines(raw);
  const additions = lines.filter((line) => line.kind === "addition").length;
  const deletions = lines.filter((line) => line.kind === "deletion").length;
  const first = lines.findIndex((line) => line.kind === "addition" || line.kind === "deletion");
  const excerpt: DiffLine[] = [];
  for (let i = first; i >= 0 && i < lines.length; i++) {
    const line = lines[i];
    if (!line || line.kind === "header" || line.kind === "context") break;
    excerpt.push(line);
  }
  const split = excerpt.findIndex((line) => line.kind === "addition");
  const shown =
    excerpt.length > 6 && split > 0
      ? [...excerpt.slice(0, Math.min(split, 3)), ...excerpt.slice(split, split + 3)]
      : excerpt.slice(0, 6);
  return {
    lines: shown,
    clipped,
    missing: change.diff == null && !change.rcPreviewOmitted,
    origin: change.rcOrigin,
    additions,
    deletions,
    hasLineCounts: !clipped && change.diff != null && (kind === "add" || kind === "delete" || first >= 0),
  };
}

function reply(turnId: string, rows: Row[], interrupted: boolean, incomplete: boolean) {
  const edits = new Map<string, { change: Change; count: number }>();
  let commands = 0,
    missing = 0;
  let title = "",
    date: number | undefined;
  let captured: Row["entry"]["rcShellEdits"];
  const record = (changes: Change[]) => {
    for (const change of changes) {
      edits.set(change.path, { change, count: (edits.get(change.path)?.count ?? 0) + 1 });
      if (change.diff == null && !change.rcPreviewOmitted) missing++;
    }
  };
  for (const { entry } of rows) {
    captured = entry.rcShellEdits ?? captured;
    const item = entry.item;
    date = entry.completedAtMs ?? entry.startedAtMs ?? date;
    if (item.type === "userMessage" && item.rcInput?.kind !== "agent" && !title)
      title = item.content
        .flatMap((input) => (input.type === "text" ? [userMessageText(input.text).body] : []))
        .join(" ")
        .trim();
    if (item.type === "commandExecution" && item.status !== "declined") {
      commands++;
      if (item.rcBashEdits) {
        record(item.rcBashEdits.changes);
        incomplete ||= item.rcBashEdits.incomplete;
      }
    }
    if (item.type === "fileChange" && item.status === "completed") record(item.changes);
  }
  if (captured) {
    record(captured.changes);
    incomplete ||= captured.incomplete;
  }
  if (!edits.size) return;
  const paths = [...edits.keys()];
  const files = [...edits.values()].map(({ change, count }, index) => {
    const parts = change.path.split("/");
    let label = parts.at(-1) ?? change.path;
    if (index < 3)
      for (
        let length = 2;
        length <= parts.length && paths.some((path) => path !== change.path && path.endsWith(`/${label}`));
        length++
      )
        label = parts.slice(-length).join("/");
    if (change.kind?.type === "update") {
      const moved =
        change.kind.move_path ??
        ("movePath" in change.kind && typeof change.kind.movePath === "string" ? change.kind.movePath : null);
      if (moved) label += ` → ${moved.split("/").at(-1)}`;
    }
    const patch = preview(change);
    return { ...patch, hasLineCounts: count === 1 && patch.hasLineCounts, label, path: change.path, count };
  });
  const observedCount = files.filter(
    (file) => file.origin === "observed" || file.origin === "observedNet",
  ).length;
  return {
    turnId,
    title: title.length > 100 ? title.slice(0, 99) + "…" : title || "Reply edits",
    date,
    commands,
    interrupted,
    incomplete,
    missing,
    observedCount,
    committedOnly: files.every((file) => file.origin === "commit" && file.count === 1),
    hasShellRecord: captured !== undefined,
    paths,
    files: files.slice(0, 3),
    totals: changeTotals(files, 0, !incomplete && !observedCount),
  };
}

export type ReplyEdits = NonNullable<ReturnType<typeof reply>>;
type Window = Pick<
  Conversation,
  "rows" | "turns" | "newer" | "older" | "activeTurnId" | "historyReloadRequired"
>;

export function createReplyProjection() {
  let previous = new Map<string, { rows: Row[]; edits: ReplyEdits; incomplete: boolean }>();
  let summaries = new Map<string, ReplyEdits>();
  return (conversation: Window) => {
    const next = new Map<string, { rows: Row[]; edits: ReplyEdits; incomplete: boolean }>();
    let changed = false;
    for (const [turnId, rows] of Map.groupBy(conversation.rows, (row) => row.entry.turnId)) {
      const turn = conversation.turns.get(turnId);
      if (
        !turn ||
        turnId === conversation.activeTurnId ||
        (conversation.newer && conversation.rows.at(-1)?.entry.turnId === turnId) ||
        !rows.some(
          ({ entry }) =>
            entry.rcShellEdits ||
            (entry.item.type === "commandExecution" && entry.item.rcBashEdits) ||
            (entry.item.type === "fileChange" && entry.item.status === "completed"),
        )
      )
        continue;
      const interrupted = turn.status !== "completed";
      const incomplete = Boolean(
        conversation.historyReloadRequired ||
          (conversation.older &&
            rows[0] === conversation.rows[0] &&
            rows[0]?.entry.item.type !== "userMessage"),
      );
      const prior = previous.get(turnId);
      if (
        prior &&
        prior.incomplete === incomplete &&
        prior.edits.interrupted === interrupted &&
        prior.rows.length === rows.length &&
        rows.every((row, i) => row === prior.rows[i])
      ) {
        next.set(turnId, prior);
      } else {
        const edits = reply(turnId, rows, interrupted, incomplete);
        if (edits) next.set(turnId, { rows, edits, incomplete });
        changed = true;
      }
    }
    const ids = [...summaries.keys()];
    if (changed || next.size !== summaries.size || [...next.keys()].some((id, i) => id !== ids[i])) {
      summaries = new Map([...next].map(([id, value]) => [id, value.edits]));
      previous = next;
    }
    return summaries;
  };
}

export function reviewReply(
  all: ReadonlyMap<string, ReplyEdits>,
  edits: ReplyEdits,
  path: string | undefined,
): ReplyReview {
  const later = new Map<string, number>();
  let after = false;
  for (const item of all.values()) {
    if (item.turnId === edits.turnId) after = true;
    else if (after && item.date !== undefined) for (const path of item.paths) later.set(path, item.date);
  }
  return { turnId: edits.turnId, title: edits.title, date: edits.date, path, later };
}
