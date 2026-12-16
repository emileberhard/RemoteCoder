import { RpcError } from "../gateway";
import { array, identifier, object, optionalString, string } from "../protocol/boundary";
import type { ChangesView } from "./conversation-marks";

export function editOriginLabel(origin?: string) {
  switch (origin) {
    case "commit":
      return "Committed during this reply";
    case "commitNet":
      return "Full commit, including earlier edits";
    case "observedNet":
      return "Net change during this reply";
    case "observed":
      return "Changed during this reply";
    default:
      return undefined;
  }
}
export type ChangeFile = {
  origin?: string;
  replyId?: string;
  editId?: string;
  originalPath?: string;
  editPosition?: string;
  previousEdit?: string;
  nextEdit?: string;
  laterAt?: number;
  hasLineCounts: boolean;
  root: string;
  patch: string;
  path?: string;
  additions: number;
  deletions: number;
  omitted?: string;
  replacedInvalidUtf8: boolean;
};
export type ChangeLineTotals = { additions: number; deletions: number };
export type ChangeTotals = { files: number; lines?: ChangeLineTotals };
export type ChangesPillCount =
  | { kind: "known"; totals: ChangeTotals }
  | { kind: "unknown" }
  | { kind: "startMissing" };
export type ChangesPillContent = {
  view?: ChangesView;
  label?: string;
  count: ChangesPillCount;
};
export type ChangeSummary = {
  roots: string[];
  sources: Record<string, string | undefined>;
  primary?: string;
  complete: boolean;
  totals: ChangeTotals;
};
export type ChangeWindow =
  | { kind: "reply"; id: string }
  | { kind: "turn"; id: string; startedAtMs: number; running: boolean; latest: boolean }
  | { kind: "since"; turnId: string; boundary: "start" | "end"; atMs?: number; turns: number };
export type ChangeScope =
  | { kind: "git"; source: string; root: string; branch?: string; base?: string }
  | { kind: "conversation"; window: ChangeWindow; commands: number; omittedAgents: number };
export type ChangeRead =
  | {
      status: "ready";
      files: ChangeFile[];
      complete: boolean;
      unlisted: number;
      label: string;
      comparison: string;
      scope?: ChangeScope;
      capturedAtMs?: number;
    }
  | { status: "unavailable"; reason: string }
  | { status: "noRecentEdits"; complete: boolean }
  | { status: "anchorMissing"; complete: boolean };
export type DiffLine = {
  offset: number;
  text: string;
  kind: "header" | "context" | "addition" | "deletion";
  oldNumber?: number;
  newNumber?: number;
};
type Reader = {
  request(
    method: string,
    params: Record<string, unknown>,
    options?: { signal?: AbortSignal },
  ): Promise<unknown>;
};
const count = (value: unknown): number => {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0)
    throw new Error("Invalid change count");
  return value;
};
const flag = (value: unknown): boolean => {
  if (typeof value !== "boolean") throw new Error("Invalid changes coverage");
  return value;
};

export function gitPath(raw: string) {
  if (!raw.startsWith('"') || !raw.endsWith('"')) return raw;
  const encoded = new TextEncoder().encode(raw.slice(1, -1));
  const bytes: number[] = [];
  const escapes: Record<number, number> = { 97: 7, 98: 8, 102: 12, 110: 10, 114: 13, 116: 9, 118: 11 };
  for (let index = 0; index < encoded.length; index++) {
    const byte = encoded[index];
    if (byte === undefined) break;
    if (byte !== 92) {
      bytes.push(byte);
      continue;
    }
    const escaped = encoded[++index];
    if (escaped === undefined) break;
    if (escaped >= 48 && escaped <= 51 && index + 2 < encoded.length) {
      const octal = String.fromCharCode(...encoded.slice(index, index + 3));
      if (/^[0-3][0-7]{2}$/.test(octal)) {
        bytes.push(Number.parseInt(octal, 8));
        index += 2;
        continue;
      }
    }
    bytes.push(escapes[escaped] ?? escaped);
  }
  return new TextDecoder().decode(new Uint8Array(bytes));
}
export function patchPath(patch: string): string | undefined {
  let path: string | undefined;
  for (const line of patch.split("\n")) {
    if (line.startsWith("@@")) break;
    const rename = /^(?:rename|copy) to (.*)$/.exec(line);
    const file = /^(?:--- |\+\+\+ )(.*)$/.exec(line);
    if (rename?.[1]) path = gitPath(rename[1]);
    else if (file?.[1] && file[1] !== "/dev/null")
      path = gitPath(file[1].replace(/\t$/, "")).replace(/^[ab]\//, "");
    else if (!path) {
      const combined = /^(?:diff --cc |diff --combined |\* Unmerged path )(.*)$/.exec(line);
      const shared = /^diff --git a\/(.*) b\/\1$/.exec(line);
      const quoted = /^diff --git ("(?:[^"\\]|\\.)*") /.exec(line);
      path = combined?.[1]
        ? gitPath(combined[1])
        : (shared?.[1] ?? (quoted?.[1] ? gitPath(quoted[1]).replace(/^a\//, "") : undefined));
    }
  }
  return path;
}
export function diffLines(patch: string): DiffLine[] {
  let parents = 0;
  let oldNumber = 0;
  let newNumber = 0;
  const result: DiffLine[] = [];
  const lines = patch.split("\n");
  if (lines.at(-1) === "") lines.pop();
  let nextOffset = 0;
  for (const raw of lines) {
    const offset = nextOffset;
    nextOffset += raw.length + 1;
    const text = raw.replace(/\r$/, "");
    const header = /^(@{2,}) ((?:-\d+(?:,\d+)? )+)\+(\d+)(?:,\d+)? \1/.exec(text);
    if (header) {
      parents = (header[1]?.length ?? 1) - 1;
      oldNumber = Number(/\d+/.exec(header[2] ?? "")?.[0]);
      newNumber = Number(header[3]);
      result.push({ offset, text, kind: "header" });
      continue;
    }
    const columns = text.slice(0, parents);
    if (!parents || columns.length !== parents || !/^[ +-]+$/.test(columns) || text.startsWith("\\")) {
      result.push({ offset, text, kind: "header" });
      continue;
    }
    if (columns.includes("-")) {
      result.push({
        offset,
        text: text.slice(parents),
        kind: "deletion",
        ...(columns[0] === "-" ? { oldNumber: oldNumber++ } : {}),
      });
    } else if (columns.includes("+")) {
      result.push({
        offset,
        text: text.slice(parents),
        kind: "addition",
        newNumber: newNumber++,
        ...(columns[0] === " " ? { oldNumber: oldNumber++ } : {}),
      });
    } else
      result.push({
        offset,
        text: text.slice(parents),
        kind: "context",
        oldNumber: oldNumber++,
        newNumber: newNumber++,
      });
  }
  return result;
}
function files(value: unknown, root: string | undefined) {
  let characters = 0;
  return array(value, 2000).map((value) => {
    const file = object(value);
    const patch = string(file.patch);
    characters += patch.length;
    if (characters > 6 * 1024 * 1024) throw new Error("Change patches exceed the response capacity");
    const headerEnd = patch.indexOf("\n@@");
    return {
      root: string(file.root ?? root, "checkout root"),
      ...(file.origin == null ? {} : { origin: string(file.origin) }),
      patch,
      path: patchPath(headerEnd >= 0 ? patch.slice(0, headerEnd) : patch),
      hasLineCounts: !patch.startsWith("* Unmerged path "),
      additions: count(file.additions),
      deletions: count(file.deletions),
      omitted: file.omitted == null ? undefined : string(object(file.omitted).reason),
      replacedInvalidUtf8: flag(file.replacedInvalidUtf8),
    };
  });
}
export function decodeChangeRead(value: unknown, label: string): ChangeRead {
  const result = object(value);
  if (result.status === "unavailable") return { status: "unavailable", reason: string(result.reason) };
  if (result.status === "anchorMissing" || result.status === "noRecentEdits")
    return { status: result.status, complete: flag(result.complete) };
  if (result.status !== "ready") throw new Error("Invalid changes response");
  const snapshot = result.snapshot ? object(result.snapshot) : result;
  const root = optionalString(snapshot.root) ?? undefined;
  const comparison = result.turn
    ? `${label} (${string(object(result.turn).id)})`
    : result.since
      ? `Since turn ${string(object(result.since).turnId)} (${string(object(result.since).boundary)})`
      : label;
  const scope = changeScope(result, snapshot);
  const captured = snapshot.capturedAtMs;
  return {
    status: "ready",
    files: files(snapshot.files, root),
    complete: flag(snapshot.complete),
    unlisted: count(snapshot.unlistedFiles),
    label,
    comparison,
    ...(scope ? { scope } : {}),
    ...(typeof captured === "number" && Number.isFinite(captured) ? { capturedAtMs: captured } : {}),
  };
}
function changeScope(
  result: Record<string, unknown>,
  snapshot: Record<string, unknown>,
): ChangeScope | undefined {
  const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);
  const time = (value: unknown) => (typeof value === "number" && Number.isFinite(value) ? value : undefined);
  if (result.snapshot) {
    const source = text(snapshot.source);
    const root = text(snapshot.root);
    if (!source || !root) return;
    const branch = text(snapshot.branch);
    const base = text(snapshot.base);
    return { kind: "git", source, root, ...(branch ? { branch } : {}), ...(base ? { base } : {}) };
  }
  const conversation = (window: ChangeWindow): ChangeScope => ({
    kind: "conversation",
    window,
    commands: count(result.commands ?? 0),
    omittedAgents: count(result.omittedAgents ?? 0),
  });
  if (result.replyId) return conversation({ kind: "reply", id: identifier(result.replyId) });
  if (result.turn) {
    const turn = object(result.turn);
    const startedAtMs = time(turn.startedAtMs);
    if (startedAtMs === undefined) return;
    return conversation({
      kind: "turn",
      id: string(turn.id),
      startedAtMs,
      running: turn.running === true,
      latest: turn.latest !== false,
    });
  }
  if (result.since) {
    const since = object(result.since);
    const atMs = time(since.atMs);
    return conversation({
      kind: "since",
      turnId: string(since.turnId),
      boundary: since.boundary === "start" ? "start" : "end",
      ...(atMs !== undefined ? { atMs } : {}),
      turns: count(result.turns ?? 0),
    });
  }
}
export function turnChangesTitle(activeTurnId: string | null | undefined) {
  return activeTurnId ? "This Turn" : "Last Turn";
}
export function changesLabel(view?: ChangesView) {
  return view?.kind === "git"
    ? { branch: "Branch", uncommitted: "Uncommitted", staged: "Staged", unstaged: "Unstaged" }[view.source]
    : view?.kind === "lastTurn"
      ? "Last Turn"
      : view?.kind === "since"
        ? "Since selected turn"
        : "Branch";
}
export async function readConversationChanges(
  reader: Reader,
  threadId: string,
  directory: string,
  view: ChangesView | undefined,
  signal: AbortSignal,
) {
  const label = changesLabel(view);
  if (view?.kind === "lastTurn" || view?.kind === "since")
    return decodeChangeRead(
      await reader.request(
        "changes/turn",
        {
          threadId,
          ...(view.kind === "since" ? { since: { turnId: view.turnId, boundary: view.boundary } } : {}),
        },
        { signal },
      ),
      label,
    );
  const source = view?.source ?? "branch";
  let result = decodeChangeRead(
    await reader.request("changes/read", { directory, source }, { signal }),
    label,
  );
  if (
    source === "branch" &&
    result.status === "unavailable" &&
    ["noBaseBranch", "noMergeBase"].includes(result.reason)
  )
    result = decodeChangeRead(
      await reader.request("changes/read", { directory, source: "uncommitted" }, { signal }),
      "Uncommitted",
    );
  return result;
}
export async function readReplyChanges(
  reader: Reader,
  threadId: string,
  reply: import("./reply-edits").ReplyReview,
  signal: AbortSignal,
) {
  const raw = object(
    await reader.request("changes/turn", { threadId, turnId: reply.turnId }, { signal }).catch((error) => {
      if (error instanceof RpcError && (error.code === -32602 || error.code === -32601))
        throw new Error("Update RemoteCoder on this host to review older replies.");
      if (signal.aborted) throw error;
      throw new Error("Couldn’t load this reply’s edits.");
    }),
  );
  if (raw.replyId !== reply.turnId || raw.status !== "ready" || raw.snapshot || raw.turn || raw.since)
    throw new Error("Couldn’t load this reply’s edits.");
  const read = decodeChangeRead(raw, "Reply edits");
  if (read.status !== "ready") throw new Error("Reply edits unavailable");
  const source = array(raw.files, 2000);
  const seen = new Set<string>();
  const paths = new Map<string, ChangeFile[]>();
  const time =
    reply.date === undefined
      ? ""
      : " (" +
        new Date(reply.date).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" }) +
        ")";
  read.comparison = "the reply to “" + reply.title + "”" + time;
  for (const [index, file] of read.files.entries()) {
    const entry = object(source[index]);
    const id = string(entry.editId);
    if (!id || seen.has(id)) throw new Error("Invalid edit identity");
    seen.add(id);
    file.replyId = reply.turnId;
    file.editId = id;
    file.originalPath = string(entry.originalPath);
    file.laterAt = reply.later.get(file.originalPath);
    if (file.omitted === "notRecorded") file.hasLineCounts = false;
    const group = paths.get(file.originalPath) ?? [];
    group.push(file);
    paths.set(file.originalPath, group);
  }
  for (const group of paths.values())
    if (group.length > 1)
      for (const [index, file] of group.entries()) {
        file.editPosition = "Edit " + (index + 1) + " of " + group.length;
        file.previousEdit = group[index - 1]?.editId;
        file.nextEdit = group[index + 1]?.editId;
      }
  read.files.sort((a, b) => (a.root < b.root ? -1 : a.root > b.root ? 1 : 0));
  return read;
}

export type ReviewAnchor = Readonly<{
  replyId?: string;
  editId?: string;
  editPosition?: string;
  comparison: string;
  root: string;
  path: string;
  side: "old" | "new";
  line: number;
  marker: "+" | "-" | " ";
  excerpt: string;
}>;
export type ReviewNote = Readonly<{ anchor: ReviewAnchor; text: string }>;
export const reviewAnchorKey = (anchor: ReviewAnchor) =>
  JSON.stringify([
    anchor.replyId ?? anchor.comparison,
    anchor.editId ? null : anchor.root,
    anchor.editId ? null : anchor.path,
    anchor.side,
    anchor.line,
    anchor.editId,
    anchor.excerpt,
  ]);
export function reviewAnchor(file: ChangeFile, line: DiffLine, comparison: string): ReviewAnchor | undefined {
  const number = line.kind === "deletion" ? line.oldNumber : line.newNumber;
  if (!file.path || number === undefined || line.kind === "header") return;
  return {
    comparison,
    ...(file.editId ? { editId: file.editId, replyId: file.replyId, editPosition: file.editPosition } : {}),
    root: file.root,
    path: file.path,
    side: line.kind === "deletion" ? "old" : "new",
    line: number,
    marker: line.kind === "addition" ? "+" : line.kind === "deletion" ? "-" : " ",
    excerpt: line.text,
  };
}
export function reviewCommentsPrompt(notes: readonly ReviewNote[]): string | undefined {
  const groups = new Map<string, ReviewNote[]>();
  for (const note of notes) {
    if (!note.text.trim()) continue;
    const key = JSON.stringify([note.anchor.comparison, note.anchor.root]);
    groups.set(key, [...(groups.get(key) ?? []), note]);
  }
  if (!groups.size) return;
  return [...groups.values()]
    .map((group) => {
      const first = group[0]?.anchor;
      const comments = group.map(({ anchor, text }) => {
        const excerpt = [...anchor.excerpt];
        const quoted = excerpt.length > 200 ? `${excerpt.slice(0, 200).join("")}…` : anchor.excerpt;
        return `${anchor.path}:${anchor.line}${anchor.editPosition ? " (" + anchor.editPosition.toLowerCase() + ")" : ""}${anchor.side === "old" ? " (removed line)" : ""}\n> ${anchor.marker} ${quoted}\n${text.trim()}`;
      });
      return `Review comments on ${first?.comparison} in ${first?.root}:\n\n${comments.join("\n\n")}`;
    })
    .join("\n\n");
}

export function changeTotals(
  listed: readonly Pick<ChangeFile, "hasLineCounts" | "additions" | "deletions">[],
  unlisted: number,
  complete: boolean,
): ChangeTotals {
  let additions = 0;
  let deletions = 0;
  let knowsEveryCount = complete && unlisted === 0;
  for (const file of listed) {
    if (file.hasLineCounts) {
      additions += file.additions;
      deletions += file.deletions;
    } else knowsEveryCount = false;
  }
  return {
    files: listed.length + unlisted,
    ...(knowsEveryCount ? { lines: { additions, deletions } } : {}),
  };
}
export function sumChangeTotals(entries: readonly (ChangeTotals | undefined)[]): ChangeTotals {
  let totalFiles = 0;
  let additions = 0;
  let deletions = 0;
  let knowsEveryCount = true;
  for (const entry of entries) {
    totalFiles += entry?.files ?? 0;
    if (entry?.lines) {
      additions += entry.lines.additions;
      deletions += entry.lines.deletions;
    } else knowsEveryCount = false;
  }
  return {
    files: totalFiles,
    ...(knowsEveryCount ? { lines: { additions, deletions } } : {}),
  };
}
export function formatSinceTime(timestampMs: number, now = new Date()) {
  const date = new Date(timestampMs);
  const sameDay =
    date.getFullYear() === now.getFullYear() &&
    date.getMonth() === now.getMonth() &&
    date.getDate() === now.getDate();
  return new Intl.DateTimeFormat(
    undefined,
    sameDay ? { timeStyle: "short" } : { dateStyle: "medium", timeStyle: "short" },
  ).format(date);
}
export function changesPillLabel(
  view: ChangesView | undefined,
  since?: { atMs?: number | null },
  now = new Date(),
): string | undefined {
  if (!view || (view.kind === "git" && view.source === "branch")) return undefined;
  if (view.kind === "git") return changesLabel(view);
  if (view.kind === "lastTurn") return "Last Turn";
  if (typeof since?.atMs === "number" && Number.isFinite(since.atMs))
    return `Since ${formatSinceTime(since.atMs, now)}`;
  if (since !== undefined && view.boundary === "end") return "Since Now";
  return "Since";
}
export function isChangesPillVisible(content: ChangesPillContent): boolean {
  if (content.view !== undefined) return true;
  return content.count.kind === "known" && content.count.totals.files > 0;
}
export function decodeChangeSummary(value: unknown): ChangeSummary {
  const result = object(value);
  const worked = array(result.workedIn, 64).map((value) => {
    const checkout = object(value);
    const root = string(checkout.root);
    if (!["ready", "unavailable", "failed"].includes(String(checkout.status)))
      throw new Error("Invalid checkout coverage");
    if (checkout.status !== "ready") return { root, source: undefined, totals: undefined, changed: false };
    const snapshot = object(checkout.snapshot);
    const parsedFiles = files(snapshot.files, optionalString(snapshot.root) ?? root);
    const totals = changeTotals(parsedFiles, count(snapshot.unlistedFiles), flag(snapshot.complete));
    return {
      root,
      source: string(snapshot.source),
      totals,
      changed: totals.files > 0,
    };
  });
  return {
    roots: [
      ...new Set([
        ...worked.map((value) => value.root),
        ...array(result.inFolder, 64).map((value) => string(value)),
      ]),
    ],
    sources: Object.fromEntries(worked.map((checkout) => [checkout.root, checkout.source])),
    primary: worked.find((value) => value.changed)?.root ?? worked[0]?.root,
    complete: flag(result.complete),
    totals: sumChangeTotals(worked.map((checkout) => checkout.totals)),
  };
}
export function changeDirectories(value: unknown) {
  return decodeChangeSummary(value);
}
export async function readChangeSummary(
  reader: Reader,
  threadId: string,
  directory: string,
  source: "uncommitted" | "staged" | "unstaged" | undefined,
  signal: AbortSignal,
): Promise<ChangeSummary> {
  return decodeChangeSummary(
    await reader.request(
      "changes/summary",
      { threadId, directory, ...(source ? { source } : {}) },
      { signal },
    ),
  );
}
export function decodeTurnChangesPill(
  value: unknown,
  view: Extract<ChangesView, { kind: "lastTurn" | "since" }>,
  now = new Date(),
): ChangesPillContent {
  const result = object(value);
  if (result.status === "anchorMissing")
    return { view, label: changesPillLabel(view, undefined, now), count: { kind: "startMissing" } };
  if (result.status === "noRecentEdits")
    return {
      view,
      label: changesPillLabel(view, undefined, now),
      count: flag(result.complete)
        ? { kind: "known", totals: { files: 0, lines: { additions: 0, deletions: 0 } } }
        : { kind: "unknown" },
    };
  const read = decodeChangeRead(value, changesLabel(view));
  if (read.status !== "ready") throw new Error("Invalid turn changes response");
  const since = result.since ? object(result.since) : undefined;
  const atMs = since && typeof since.atMs === "number" ? since.atMs : null;
  return {
    view,
    label: changesPillLabel(view, since ? { atMs } : undefined, now),
    count: { kind: "known", totals: changeTotals(read.files, read.unlisted, read.complete) },
  };
}
export async function readChangesPillContent(
  reader: Reader,
  threadId: string,
  directory: string,
  view: ChangesView | undefined,
  signal: AbortSignal,
  now = new Date(),
): Promise<ChangesPillContent | undefined> {
  if (view?.kind === "lastTurn" || view?.kind === "since")
    return decodeTurnChangesPill(
      await reader.request(
        "changes/turn",
        {
          threadId,
          ...(view.kind === "since" ? { since: { turnId: view.turnId, boundary: view.boundary } } : {}),
        },
        { signal },
      ),
      view,
      now,
    );
  if (!directory) return undefined;
  const summary = await readChangeSummary(
    reader,
    threadId,
    directory,
    view?.source === "branch" ? undefined : view?.source,
    signal,
  );
  return {
    view,
    label:
      changesPillLabel(view, undefined, now) ??
      (summary.roots.length === 1 && summary.primary && summary.sources[summary.primary] === "uncommitted"
        ? "Uncommitted"
        : "Branch"),
    count: { kind: "known", totals: summary.totals },
  };
}
export async function readNewestTurnId(reader: Reader, threadId: string, signal?: AbortSignal) {
  const response = await reader.request(
    "thread/turns/list",
    { threadId, sortDirection: "desc", itemsView: "notLoaded", limit: 1 },
    signal ? { signal } : undefined,
  );
  const turn = array(object(response).data, 1)[0];
  if (!turn) throw new Error("This conversation has no turn to start from.");
  return identifier(object(turn).id);
}

export type ChangesStartPoint = Readonly<{ turnId: string; preview: string; atMs?: number }>;
export function changesStartPoints(
  messages: readonly { turnId: string; text: string; atMs?: number | null }[],
): ChangesStartPoint[] {
  const points: ChangesStartPoint[] = [];
  const seen = new Set<string>();
  for (const message of [...messages].reverse()) {
    if (points.length >= 6) break;
    if (message.turnId.startsWith("submission-") || seen.has(message.turnId)) continue;
    seen.add(message.turnId);
    const line =
      message.text
        .split(/\r?\n/)
        .map((part) => part.trim())
        .find(Boolean) ?? "";
    const characters = [...line];
    points.push({
      turnId: message.turnId,
      preview: characters.length > 80 ? `${characters.slice(0, 80).join("")}…` : line,
      ...(typeof message.atMs === "number" ? { atMs: message.atMs } : {}),
    });
  }
  return points;
}
export function changeNotices(read: Extract<ChangeRead, { status: "ready" }>): string[] {
  const notices: string[] = [];
  const scope = read.scope;
  if (scope?.kind === "conversation") {
    if (scope.window.kind === "turn" && !scope.window.latest) notices.push("Later turns made no edits.");
    if (scope.window.kind !== "reply" && scope.commands > 0)
      notices.push(
        scope.commands === 1
          ? "1 command ran. Some changes may be missing."
          : `${scope.commands} commands ran. Some changes may be missing.`,
      );
    if (scope.omittedAgents > 0)
      notices.push(
        scope.omittedAgents === 1
          ? "Edits by 1 agent aren’t included."
          : `Edits by ${scope.omittedAgents} agents aren’t included.`,
      );
  }
  if (read.unlisted > 0) {
    const more = read.files.length ? " more" : "";
    notices.push(
      read.unlisted === 1 ? `1${more} file isn’t shown.` : `${read.unlisted}${more} files aren’t shown.`,
    );
  } else if (!read.complete)
    notices.push(
      scope?.kind === "conversation"
        ? "Some history couldn’t be read, so edits may be missing."
        : "This comparison is too large to read completely.",
    );
  return notices;
}
export function changeDetail(
  read: Extract<ChangeRead, { status: "ready" }>,
  displayPath: (path: string) => string,
  now = new Date(),
): string | undefined {
  const scope = read.scope;
  if (!scope || read.capturedAtMs === undefined) return;
  const time = new Intl.DateTimeFormat(undefined, { timeStyle: "short" }).format(new Date(read.capturedAtMs));
  if (scope.kind === "git") {
    const against = scope.source === "branch" && scope.base ? ` against ${scope.base}` : "";
    return `${scope.branch ?? "Detached HEAD"}${against} · ${displayPath(scope.root)} · ${time}`;
  }
  const window = scope.window;
  if (window.kind === "reply") return;
  if (window.kind === "turn") {
    const start = formatSinceTime(window.startedAtMs, now);
    return window.running
      ? `Turn started ${start}, still running · ${time}`
      : `Turn started ${start} · ${time}`;
  }
  const turns = window.turns === 1 ? "1 turn" : `${window.turns} turns`;
  if (window.atMs === undefined) return `Counting after the running turn · ${time}`;
  const start = formatSinceTime(window.atMs, now);
  return window.boundary === "end"
    ? `After the reply at ${start} · ${turns} · ${time}`
    : `From the prompt at ${start} · ${turns} · ${time}`;
}
