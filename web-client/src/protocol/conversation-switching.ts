import { array, identifier, object, optionalString, type Provider, string } from "./boundary";

export type SwitchAction =
  | "switch"
  | "start"
  | "steer"
  | "interrupt"
  | "queue"
  | "fork"
  | "compact"
  | "voice"
  | "rename"
  | "changes";
const switchActions: ReadonlySet<string> = new Set<SwitchAction>([
  "switch",
  "start",
  "steer",
  "interrupt",
  "queue",
  "fork",
  "compact",
  "voice",
  "rename",
  "changes",
]);
export type SwitchSelection = Readonly<{
  provider: Provider;
  model: string;
  effort: string | null;
  route: string | null;
  serviceTier: string | null;
  summary: string | null;
}>;
export type SwitchExecution = Readonly<{
  turnId: string;
  provider: Provider;
  model: string | null;
  effort: string | null;
}>;
export type SwitchHeader = Readonly<{
  threadId: string;
  cwd: string | null;
  revision: number;
  selection: SwitchSelection;
  observationMode: "gateway" | "native";
  switched: boolean;
  actions: ReadonlySet<SwitchAction>;
  active: SwitchExecution | null;
  switchDisabledReason: string | null;
}>;
export type TurnSwitch = Readonly<{
  provider: Provider;
  model: string;
  revision: number;
  coverage: "native" | "complete" | "partial" | "unavailable";
}>;

function provider(value: unknown): Provider {
  if (value === "codex" || value === "claude" || value === "antigravity") return value;
  throw new Error("Gateway sent an unknown harness");
}
function revision(value: unknown): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0)
    throw new Error("Gateway sent an invalid revision");
  return value;
}

export function switchSelection(value: unknown): SwitchSelection {
  const record = object(value);
  return {
    provider: provider(record.provider),
    model: identifier(record.model),
    effort: optionalString(record.effort),
    route: optionalString(record.route),
    serviceTier: optionalString(record.serviceTier),
    summary: optionalString(record.summary),
  };
}

export function switchHeader(value: unknown): SwitchHeader {
  const record = object(value);
  const mode = string(record.observationMode);
  if (mode !== "gateway" && mode !== "native") throw new Error("Gateway sent an unknown observation mode");
  const active = record.active == null ? null : object(record.active);
  return {
    threadId: identifier(record.threadId),
    cwd: optionalString(record.cwd),
    revision: revision(record.revision),
    selection: switchSelection(record.selection),
    observationMode: mode,
    switched: record.switched === true,
    actions: new Set(
      array(record.actions ?? [], 32).filter(
        (action): action is SwitchAction => typeof action === "string" && switchActions.has(action),
      ),
    ),
    active: active
      ? {
          turnId: identifier(active.turnId),
          provider: provider(active.provider),
          model: optionalString(active.model),
          effort: optionalString(active.effort),
        }
      : null,
    switchDisabledReason: optionalString(record.switchDisabledReason),
  };
}

export function turnSwitch(value: unknown): TurnSwitch | undefined {
  if (value == null) return undefined;
  try {
    const record = object(value);
    const coverage = string(record.coverage);
    if (
      coverage !== "native" &&
      coverage !== "complete" &&
      coverage !== "partial" &&
      coverage !== "unavailable"
    )
      return undefined;
    return {
      provider: provider(record.provider),
      model: identifier(record.model),
      revision: revision(record.revision),
      coverage,
    };
  } catch {
    return undefined;
  }
}

export function allowsSwitching(header: SwitchHeader | undefined) {
  return header?.switchDisabledReason === null && header.actions.has("switch");
}

export function allowsAction(header: SwitchHeader | undefined, action: SwitchAction): boolean | undefined {
  if (!header) return undefined;
  if (!header.actions.has(action)) return false;
  return header.switched ? true : undefined;
}

export const actionUnavailable = "Not available in this chat.";

export function coverageHarnesses(header: SwitchHeader): ReadonlySet<Provider> {
  return new Set([header.selection.provider, ...(header.active ? [header.active.provider] : [])]);
}

export type SubscriptionState = Readonly<{ epoch: string; watermark: number; resyncRequired: boolean }>;
export type ReplayCursor = Readonly<{ epoch: string; sequence: number }>;

export function subscriptionStates(value: unknown): Map<string, SubscriptionState> {
  return new Map(
    array(object(value).subscriptions, 64).map((entry) => {
      const state = object(entry);
      if (typeof state.resyncRequired !== "boolean") throw new Error("Gateway sent an invalid subscription");
      return [
        identifier(state.threadId),
        {
          epoch: identifier(state.epoch),
          watermark: revision(state.watermark),
          resyncRequired: state.resyncRequired,
        },
      ];
    }),
  );
}

export function distinctActiveExecution(header: SwitchHeader | undefined): SwitchExecution | undefined {
  const active = header?.active;
  if (!header || !active) return undefined;
  return active.provider !== header.selection.provider ||
    (active.model !== null && active.model !== header.selection.model) ||
    (active.effort !== null && header.selection.effort !== null && active.effort !== header.selection.effort)
    ? active
    : undefined;
}

export type ReceiptOutcome =
  | { kind: "started"; turnId: string }
  | { kind: "steered"; turnId: string }
  | { kind: "pending" }
  | { kind: "notSent"; reason: string }
  | { kind: "uncertain"; reason: string };
export type InputReceipt = Readonly<{
  threadId: string;
  inputId: string;
  disposition: string;
  turnId: string | null;
  reason: string | null;
}>;

export function inputReceipt(value: unknown): InputReceipt {
  const record = object(value);
  return {
    threadId: identifier(record.threadId),
    inputId: identifier(record.inputId),
    disposition: string(record.disposition),
    turnId: optionalString(record.turnId),
    reason: optionalString(record.reason),
  };
}

export function receiptOutcome(receipt: InputReceipt): ReceiptOutcome {
  switch (receipt.disposition) {
    case "accepted":
    case "recovering":
      return receipt.turnId
        ? { kind: "started", turnId: receipt.turnId }
        : { kind: "uncertain", reason: "The gateway accepted the message without naming its turn." };
    case "delivered":
      return receipt.turnId
        ? { kind: "steered", turnId: receipt.turnId }
        : { kind: "uncertain", reason: "The gateway delivered the message without naming its turn." };
    case "unknown":
      return receipt.reason === "inactiveUnknown"
        ? { kind: "uncertain", reason: "The chat stopped before confirming this message." }
        : { kind: "pending" };
    case "claimed":
    case "sending":
      return { kind: "pending" };
    case "wait":
      return { kind: "notSent", reason: receipt.reason ?? "The chat was busy, so this message wasn't sent." };
    case "skipped":
    case "blocked":
    case "conflict":
    case "notStarted":
      return { kind: "notSent", reason: receipt.reason ?? "The gateway didn't send this message." };
    case "missing":
      return {
        kind: "uncertain",
        reason: receipt.reason ?? "The gateway has no record of this message after it may have been sent.",
      };
    default:
      return { kind: "uncertain", reason: `The gateway reported an unknown outcome: ${receipt.disposition}` };
  }
}
