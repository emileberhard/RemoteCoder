import { providerTraits } from "../protocol/agent-provider";
import { identifier, object, optionalString, type Provider, string } from "../protocol/boundary";
import { type SwitchHeader, switchHeader } from "../protocol/conversation-switching";
import type { Thread } from "../protocol/generated/v2/Thread";
export type ConversationAgentRelation = {
  parentHostID?: string;
  parentThreadId: string;
  parentAccountId: string | null;
  agentId: string;
};
export type ConversationAgentClassification =
  { kind: "unresolved" } | { kind: "root" } | { kind: "child"; relation: ConversationAgentRelation };
export type ConversationHeader = Pick<
  Thread,
  | "id"
  | "name"
  | "preview"
  | "cwd"
  | "model"
  | "reasoningEffort"
  | "status"
  | "canAcceptDirectInput"
  | "extra"
> & {
  provider: Provider;
  modelProvider?: string;
  updatedAt: number | null;
  createdAt: number | null;
  lastTurnCompletedAt: number | null;
  recencyAt: number | null;
  nativeParentThreadId: string | null;
  nativeParentHostId?: string;
  forkedFromThreadId: string | null;
  spawnedAsSubAgent: boolean;
  agentClassification: ConversationAgentClassification;
  switching?: SwitchHeader;
};
export function conversationHeader(value: unknown, provider: Provider): ConversationHeader {
  const record = object(value);
  const switching = record.rcConversation == null ? undefined : switchHeader(record.rcConversation);
  const header = threadHeader(record, provider);
  return switching ? withSwitchHeader(header, switching) : header;
}
export function withSwitchHeader(header: ConversationHeader, switching: SwitchHeader): ConversationHeader {
  const { modelProvider, ...rest } = header;
  const selection = switching.selection;
  return {
    ...rest,
    provider: selection.provider,
    model: selection.model,
    reasoningEffort: selection.effort as ConversationHeader["reasoningEffort"],
    ...(switching.switched || modelProvider === undefined ? {} : { modelProvider }),
    switching,
  };
}
function threadHeader(record: Record<string, unknown>, provider: Provider): ConversationHeader {
  const status = object(record.status);
  identifier(status.type);
  const timestamp = (key: string) => {
    const value = record[key];
    if (value == null) return null;
    if (typeof value !== "number" || !Number.isSafeInteger(value))
      throw new Error("Invalid thread timestamp");
    return value;
  };
  const source =
    typeof record.source === "object" && record.source !== null ? object(record.source) : undefined;
  const subAgent =
    source && typeof source.subAgent === "object" && source.subAgent !== null
      ? object(source.subAgent)
      : undefined;
  const spawn = subAgent?.thread_spawn == null ? undefined : object(subAgent.thread_spawn);
  const parent = record.parent == null ? undefined : object(record.parent);
  const relation = record.agentRelation == null ? undefined : agentRelation(record.agentRelation);
  return {
    id: identifier(record.id),
    name: optionalString(record.name),
    preview: string(record.preview ?? ""),
    cwd: string(record.cwd),
    model: optionalString(record.model),
    ...(typeof record.modelProvider === "string" ? { modelProvider: record.modelProvider } : {}),
    reasoningEffort:
      record.reasoningEffort == null
        ? null
        : (string(record.reasoningEffort) as ConversationHeader["reasoningEffort"]),
    updatedAt: timestamp("updatedAt"),
    createdAt: timestamp("createdAt"),
    lastTurnCompletedAt: timestamp("lastTurnCompletedAt"),
    recencyAt: timestamp("recencyAt"),
    status: status as ConversationHeader["status"],
    canAcceptDirectInput:
      typeof record.canAcceptDirectInput === "boolean" ? record.canAcceptDirectInput : null,
    extra: record.extra == null ? null : (object(record.extra) as ConversationHeader["extra"]),
    provider,
    nativeParentThreadId:
      record.parent === null
        ? null
        : parent
          ? identifier(parent.threadId)
          : optionalString(record.parentThreadId ?? spawn?.parent_thread_id),
    nativeParentHostId: parent ? identifier(parent.hostId).toLowerCase() : undefined,
    forkedFromThreadId: optionalString(record.forkedFromId),
    spawnedAsSubAgent: spawn !== undefined,
    agentClassification: relation
      ? { kind: "child", relation }
      : record.parent === null
        ? { kind: "root" }
        : { kind: "unresolved" },
  };
}

export function agentRelation(value: unknown): ConversationAgentRelation {
  const relation = object(value);
  return {
    ...(relation.parentHostID == null
      ? {}
      : { parentHostID: identifier(relation.parentHostID).toLowerCase() }),
    parentThreadId: identifier(relation.parentThreadId),
    parentAccountId: optionalString(relation.parentAccountId),
    agentId: identifier(relation.agentId),
  };
}
export function replaysFromGatewayHistory(header: ConversationHeader) {
  return header.switching
    ? header.switching.observationMode === "gateway"
    : providerTraits(header.provider).replaysFromGatewayHistory;
}
export function forksAtTurnBoundaries(header: ConversationHeader, forksItems: boolean) {
  return header.switching?.switched
    ? header.switching.actions.has("fork")
    : forksItems || providerTraits(header.provider).forksAtTurnBoundaries;
}
export function subscribesToGatewayContent(header: ConversationHeader) {
  return header.switching ? header.switching.observationMode === "gateway" : header.provider === "claude";
}
export function asksQuestions(header: ConversationHeader) {
  return header.switching?.switched === true || header.provider === "codex";
}
export function isNativeAgent(header: ConversationHeader) {
  return header.nativeParentThreadId !== null || header.spawnedAsSubAgent;
}
export function isDelegatedAgent(header: ConversationHeader) {
  return isNativeAgent(header) || header.agentClassification.kind === "child";
}
export function agentParentThreadId(header: ConversationHeader) {
  if (!isDelegatedAgent(header) || header.agentClassification.kind === "root") return undefined;
  return header.agentClassification.kind === "child"
    ? header.agentClassification.relation.parentThreadId
    : (header.nativeParentThreadId ?? undefined);
}
export function acceptsDirectInput(header: ConversationHeader) {
  return header.canAcceptDirectInput ?? !header.spawnedAsSubAgent;
}
export function retainHeaderKnowledge(
  header: ConversationHeader,
  previous: ConversationHeader | undefined,
): ConversationHeader {
  if (!previous) return header;
  return {
    ...header,
    canAcceptDirectInput:
      header.canAcceptDirectInput ?? (previous.canAcceptDirectInput === false ? false : null),
    lastTurnCompletedAt:
      header.lastTurnCompletedAt === null
        ? previous.lastTurnCompletedAt
        : previous.lastTurnCompletedAt === null
          ? header.lastTurnCompletedAt
          : Math.max(header.lastTurnCompletedAt, previous.lastTurnCompletedAt),
    agentClassification:
      header.agentClassification.kind === "unresolved" && !header.nativeParentHostId
        ? previous.agentClassification
        : header.agentClassification,
    nativeParentThreadId: header.nativeParentThreadId ?? previous.nativeParentThreadId,
    nativeParentHostId:
      header.nativeParentThreadId == null ? previous.nativeParentHostId : header.nativeParentHostId,
    spawnedAsSubAgent: header.spawnedAsSubAgent || previous.spawnedAsSubAgent,
    ...(previous.switching && (!header.switching || header.switching.revision <= previous.switching.revision)
      ? withSwitchHeader(header, previous.switching)
      : {}),
  };
}

export function latestActivityAt(header: ConversationHeader): number | null {
  const recency = header.recencyAt ?? header.createdAt;
  const completion = header.lastTurnCompletedAt ?? header.createdAt;
  if (recency === null) return completion;
  if (completion === null) return recency;
  return Math.max(recency, completion);
}

const nativeRoutes: Record<Provider, readonly string[]> = {
  codex: ["openai"],
  claude: ["claude", "anthropic"],
  antigravity: ["antigravity"],
};
export function threadModelRoute(header: Pick<ConversationHeader, "provider" | "modelProvider">) {
  if (header.modelProvider === undefined) return undefined;
  return nativeRoutes[header.provider].includes(header.modelProvider)
    ? ({ kind: "native" } as const)
    : ({ kind: "external", id: header.modelProvider } as const);
}
