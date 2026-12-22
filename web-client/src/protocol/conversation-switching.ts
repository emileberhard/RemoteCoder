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
export type InputHold = Readonly<{ message: string }>;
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
  inputHold: InputHold | null;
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
function userMessage(value: unknown): string | null {
  return typeof value === "string" && value.trim() ? value : null;
}
function inputHold(value: unknown): InputHold | null {
  const message =
    value && typeof value === "object" ? userMessage((value as Record<string, unknown>).message) : null;
  return message ? { message } : null;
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

export function chosenSelection(
  current: SwitchSelection,
  choice: Readonly<{ provider: Provider; id: string; modelProvider?: string | null }>,
  effort: string,
  serviceTier: string | null | undefined,
): SwitchSelection {
  return {
    provider: choice.provider,
    model: choice.id,
    effort: effort || null,
    route: choice.modelProvider ?? null,
    serviceTier: serviceTier === undefined ? current.serviceTier : serviceTier,
    summary: choice.provider === current.provider ? current.summary : null,
  };
}

export function sameSelection(left: SwitchSelection, right: SwitchSelection): boolean {
  return (
    left.provider === right.provider &&
    left.model === right.model &&
    left.effort === right.effort &&
    left.route === right.route &&
    left.serviceTier === right.serviceTier &&
    left.summary === right.summary
  );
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
    inputHold: inputHold(record.inputHold),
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
  message: string | null;
}>;

export function inputReceipt(value: unknown): InputReceipt {
  const record = object(value);
  return {
    threadId: identifier(record.threadId),
    inputId: identifier(record.inputId),
    disposition: string(record.disposition),
    turnId: optionalString(record.turnId),
    reason: optionalString(record.reason),
    message: userMessage(record.message),
  };
}

export function rejectsSteer(receipt: InputReceipt) {
  return (
    (receipt.disposition === "conflict" && receipt.reason === "turnChanged") ||
    ((receipt.disposition === "skipped" || receipt.disposition === "notStarted") &&
      receipt.reason === "turnNotRunning")
  );
}

const refusals: ReadonlyMap<string | null, string> = new Map([
  ["busy", "The chat was busy, so this message wasn't sent."],
  ["revisionChanged", "The chat's model changed, so this message wasn't sent."],
  ["turnChanged", "The reply you were guiding ended, so this message wasn't sent."],
  ["turnNotRunning", "The reply you were guiding ended, so this message wasn't sent."],
  ["gatewayRestartedBeforeSend", "The gateway restarted before sending this message."],
]);

export function receiptOutcome(receipt: InputReceipt): ReceiptOutcome {
  const notSent = (fallback: string): ReceiptOutcome => ({
    kind: "notSent",
    reason: receipt.message ?? fallback,
  });
  const uncertain = (fallback: string): ReceiptOutcome => ({
    kind: "uncertain",
    reason: receipt.message ?? fallback,
  });
  switch (receipt.disposition) {
    case "accepted":
    case "recovering":
      return receipt.turnId
        ? { kind: "started", turnId: receipt.turnId }
        : uncertain("The gateway accepted the message without naming its turn.");
    case "delivered":
      return receipt.turnId
        ? { kind: "steered", turnId: receipt.turnId }
        : uncertain("The gateway delivered the message without naming its turn.");
    case "unknown":
      if (receipt.reason === "inactiveUnknown")
        return uncertain("The chat stopped before confirming this message.");
      if (receipt.reason === "evidenceUnavailable")
        return uncertain("The gateway can't confirm this message yet, so it's holding later messages.");
      return { kind: "pending" };
    case "claimed":
    case "sending":
      return { kind: "pending" };
    case "wait":
      if (receipt.reason === "backgroundWork")
        return notSent("Wait for Claude’s background work to finish before switching.");
      return notSent(
        receipt.reason === "evidenceUnavailable"
          ? "An earlier message is still unconfirmed, so this one wasn't sent."
          : "The chat was busy, so this message wasn't sent.",
      );
    case "skipped":
    case "blocked":
    case "conflict":
    case "notStarted":
      return notSent(refusals.get(receipt.reason) ?? "The gateway didn't send this message.");
    case "missing":
      return uncertain("The gateway has no record of this message yet.");
    default:
      return uncertain("The gateway couldn't confirm whether this message was sent.");
  }
}
