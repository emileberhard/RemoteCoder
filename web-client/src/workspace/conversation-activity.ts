import { providerForThread } from "../protocol/agent-provider";
import { array, identifier, object, type Provider } from "../protocol/boundary";
import { coverageHarnesses, type SwitchHeader } from "../protocol/conversation-switching";
import type { ConversationHeader } from "./conversation-header";
export type ConversationActivityState = "working" | "waiting" | "idle" | "unknown";

export type ConversationActivity = Readonly<{
  states: ReadonlyMap<string, ConversationActivityState>;
  waitingSince: ReadonlyMap<string, number>;
}>;
export function conversationActivity(
  value: unknown,
  threads: readonly ConversationHeader[],
): ConversationActivity {
  const snapshot = object(value);
  const coverage = object(snapshot.coverage);
  const external = snapshot.externalActivity == null ? undefined : object(snapshot.externalActivity);
  const active = new Set(
    array(snapshot.activeTurns, 1000).map((entry) => identifier(object(entry).threadId)),
  );
  const sessions = new Map<string, ConversationActivityState>();
  const times = new Map<string, number>();
  if (external)
    for (const value of array(external.sessions, 4000)) {
      const session = object(value);
      const id = identifier(session.threadId);
      if (!["working", "waiting", "idle", "unknown"].includes(String(session.state)))
        throw new Error("Invalid conversation activity");
      if (!sessions.has(id)) sessions.set(id, session.state as ConversationActivityState);
      if (session.waitingSince != null) {
        if (typeof session.waitingSince !== "number" || !Number.isSafeInteger(session.waitingSince))
          throw new Error("Invalid waiting timestamp");
        times.set(id, Math.max(times.get(id) ?? -Infinity, session.waitingSince));
      }
    }
  const covers = harnessCoverage(coverage, external);
  const switched = new Map(
    threads.flatMap((thread) =>
      thread.switching?.switched ? [[thread.id, coverageHarnesses(thread.switching)] as const] : [],
    ),
  );
  const available = (id: string) => [...(switched.get(id) ?? [providerForThread(id)])].every(covers);
  const state = (id: string): ConversationActivityState =>
    active.has(id) ? "working" : available(id) ? (sessions.get(id) ?? "idle") : "unknown";
  const owners = snapshot.agentOwners == null ? {} : object(snapshot.agentOwners);
  const ownerStates = new Map<string, ConversationActivityState>();
  for (const [child, raw] of Object.entries(owners)) {
    const owner = identifier(raw);
    const childState = state(child);
    if (childState === "working" || childState === "waiting") ownerStates.set(owner, "working");
    else if (childState === "unknown" && !ownerStates.has(owner)) ownerStates.set(owner, "unknown");
  }
  const states = new Map<string, ConversationActivityState>();
  const waitingSince = new Map<string, number>();
  for (const thread of threads) {
    const own = state(thread.id);
    const parent = ownerStates.get(thread.id);
    states.set(
      thread.id,
      parent === "working" ? "working" : parent === "unknown" && own === "idle" ? "unknown" : own,
    );
    const since = times.get(thread.id);
    if (since !== undefined && available(thread.id) && states.get(thread.id) === "waiting")
      waitingSince.set(thread.id, since);
  }
  return { states, waitingSince };
}

export type DispatchBlock = "otherClient" | "externalWork" | "unknown";
export const dispatchBlockLabel: Record<DispatchBlock, string> = {
  otherClient: "Open in another client",
  externalWork: "Active in another client",
  unknown: "Waiting for session status",
};
export const dispatchBlockMessage: Record<DispatchBlock, string> = {
  otherClient:
    "This conversation is open in another client. Take it over here before sending or starting Voice Mode.",
  externalWork:
    "This conversation is active in another client. Wait for it to finish before sending or starting Voice Mode here.",
  unknown:
    "Could not verify whether this conversation is already running. Try again when its activity status is available.",
};

export function externalActivityState(
  value: unknown,
  threadId: string,
): ConversationActivityState | undefined {
  if (value === undefined) return undefined;
  const snapshot = object(value);
  if (array(snapshot.activeTurns, 1000).some((entry) => object(entry).threadId === threadId))
    return "working";
  const external = snapshot.externalActivity == null ? undefined : object(snapshot.externalActivity);
  const session = external
    ? array(external.sessions, 4000)
        .map(object)
        .find((entry) => entry.threadId === threadId)
    : undefined;
  return session ? (session.state as ConversationActivityState) : undefined;
}

export function dispatchBlock(
  value: unknown,
  threadId: string,
  hasManagedTurn: boolean,
  switching?: SwitchHeader,
): DispatchBlock | undefined {
  if (hasManagedTurn) return undefined;
  if (value === undefined) return "unknown";
  const snapshot = object(value);
  const coverage = object(snapshot.coverage);
  if (array(snapshot.activeTurns, 1000).some((entry) => object(entry).threadId === threadId))
    return undefined;
  const external = snapshot.externalActivity == null ? undefined : object(snapshot.externalActivity);
  const covers = harnessCoverage(coverage, external);
  const covered = [
    ...(switching?.switched ? coverageHarnesses(switching) : [providerForThread(threadId)]),
  ].every(covers);
  if (!external || !covered) return "unknown";
  const sessions = array(external.sessions, 4000)
    .map(object)
    .filter((session) => session.threadId === threadId);
  const owners = sessions.map((session) => session.owner);
  if (owners.includes("client")) return "otherClient";
  if (owners.includes("gateway")) return undefined;
  const state = sessions[0]?.state ?? "idle";
  if (state === "idle") return undefined;
  return state === "working" || state === "waiting" ? "externalWork" : "unknown";
}

function harnessCoverage(coverage: Record<string, unknown>, external: Record<string, unknown> | undefined) {
  return (provider: Provider) =>
    provider === "claude"
      ? external?.claudeAvailable === true
      : provider === "antigravity"
        ? coverage.antigravity === true
        : external?.codexAvailable === true && coverage.codex === true;
}
