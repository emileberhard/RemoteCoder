import { array, object, type Provider } from "../protocol/boundary";

export type ResetOffer = Readonly<{
  id: string;
  title?: string;
  remaining: number;
  expiresAt: number | null;
  usableNow?: boolean;
}>;
export type AccountResets = Readonly<{
  state: "known" | "unavailable";
  observedAt?: number;
  available?: number;
  offers: readonly ResetOffer[] | null;
  error?: string;
}>;
export type ResetAttempt = Readonly<{
  provider: Provider;
  accountId: string;
  accountName: string;
  resetId: string;
  title: string;
  key: string;
  hostId: string;
  createdAt: number;
}>;
export type ResetRedemption =
  | Readonly<{ phase: "submitting" | "retrying"; attempt: ResetAttempt }>
  | Readonly<{ phase: "unconfirmed" | "retryRefused"; attempt: ResetAttempt; message: string }>
  | Readonly<{ phase: "completed" | "failed"; message: string }>;
export type ResetSendResult = Readonly<{ status: number; body: unknown }>;
export type ResetSend = (hostId: string, path: string, body: unknown) => Promise<ResetSendResult>;
type Certainty = "refused" | "unconfirmed" | "notSubmitted";

const staleSeconds = 900;
const ledgerKey = "remotecoder.resetRedemptions.v1";
const ledgerLimit = 128;
export const unconfirmedMessage = "Reset not confirmed. Retrying can't use a second reset.";
const unknownOutcome = " The original outcome is still unknown.";
const credentialCodes = new Set([
  "reauthorization_required",
  "reset_credential_missing",
  "reset_credential_unavailable",
  "codex_credential_unavailable",
]);
const gatewayUnavailableCodes = new Set([
  "gateway_stopping",
  "accounts_busy",
  "router_unavailable",
  "router_stopping",
  "router_key_unavailable",
  "router_retry_later",
  "account_management_unavailable",
]);

const count = (value: unknown) =>
  Number.isSafeInteger(value) && Number(value) >= 0 ? Number(value) : undefined;
const seconds = (value: unknown) => (typeof value === "number" && Number.isFinite(value) ? value : undefined);
const text = (value: unknown) => (typeof value === "string" ? value : undefined);

export function parseResets(value: unknown): AccountResets | undefined {
  if (value == null) return undefined;
  try {
    const resets = object(value);
    if (resets.state === "unavailable")
      return {
        state: "unavailable",
        observedAt: seconds(resets.observedAt),
        offers: null,
        error: text(resets.error),
      };
    if (resets.state !== "known") throw new Error("Unknown reset state");
    return {
      state: "known",
      observedAt: seconds(resets.observedAt),
      available: count(resets.available),
      offers:
        resets.offers == null
          ? null
          : array(resets.offers, 64).map((entry) => {
              const offer = object(entry);
              const remaining = count(offer.remaining);
              if (typeof offer.id !== "string" || remaining === undefined)
                throw new Error("Invalid reset offer");
              return {
                id: offer.id,
                title: text(offer.title),
                remaining,
                expiresAt: seconds(offer.expiresAt) ?? null,
                usableNow: typeof offer.usableNow === "boolean" ? offer.usableNow : undefined,
              };
            }),
    };
  } catch {
    return { state: "unavailable", offers: null, error: "upstream_unavailable" };
  }
}

export const knownResetCount = (resets: AccountResets | undefined) =>
  resets?.state === "known" ? resets.available : undefined;
export const resetsStale = (resets: AccountResets | undefined, now: number) =>
  resets?.state !== "known" || resets.observedAt === undefined || now - resets.observedAt > staleSeconds;
export const offerTitle = (offer: ResetOffer) => offer.title ?? "Usage reset";
export const canUseOffer = (offer: ResetOffer, now: number) =>
  offer.remaining > 0 && offer.usableNow !== false && (offer.expiresAt === null || offer.expiresAt > now);

export function resetsUnavailableMessage(code: string | undefined, accountName: string) {
  return code && credentialCodes.has(code)
    ? `Sign-in needed for ${accountName}. Ask an agent to reconnect it.`
    : "Resets unavailable. Refresh to try again.";
}

export function resetRefusalMessage(code: string | undefined) {
  if (code && credentialCodes.has(code)) return "Sign-in needed. Ask an agent to reconnect this account.";
  if (code && gatewayUnavailableCodes.has(code)) return "Gateway unavailable. Try again shortly.";
  switch (code) {
    case "reset_account_changed":
      return "Account changed. Refresh it before using a reset.";
    case "noCredit":
      return "No resets left. Refresh this account.";
    case "already_used":
    case "alreadyRedeemed":
      return "Reset already used. Refresh this account.";
    case "cooldown":
      return "Reset is cooling down. Try again later.";
    case "ineligible":
      return "This account is not eligible for a reset.";
    case "redeem_in_progress":
    case "redeem_unconfirmed_pending":
      return "Another reset is pending. Try again later.";
    default:
      return "Reset declined. Refresh this account.";
  }
}

export function submissionCertainty(status: number, code: string | undefined): Certainty {
  if (
    (status === 409 && (code === "redeem_in_progress" || code === "redeem_unconfirmed_pending")) ||
    (status === 502 && code === "router_unauthorized") ||
    (status === 429 && code === "accounts_busy") ||
    (status === 503 && code !== undefined && gatewayUnavailableCodes.has(code))
  )
    return "notSubmitted";
  if (
    (status === 404 && code === "account_not_found") ||
    (status === 409 && (code === "reset_account_unbound" || code === "reset_account_changed")) ||
    (status === 503 && code === "reset_credential_unavailable") ||
    (status === 400 && code === "invalid_request")
  )
    return "refused";
  return "unconfirmed";
}

const outcomeMessages: Readonly<Record<string, string>> = {
  reset: "Reset used",
  alreadyRedeemed: "Reset already used",
  notNeeded: "No reset needed",
};
const failure = (error: unknown) => (error instanceof Error ? error.message : String(error));

function redemptionOutcome(body: unknown) {
  if (typeof body !== "object" || body === null || Array.isArray(body)) return undefined;
  const { outcome, reason } = body as { outcome?: unknown; reason?: unknown };
  if (outcome === "refused") return { refused: true, message: resetRefusalMessage(text(reason)) };
  return typeof outcome === "string" && Object.hasOwn(outcomeMessages, outcome)
    ? { refused: false, message: outcomeMessages[outcome] as string }
    : undefined;
}

function decodeAttempt(value: unknown): ResetAttempt | undefined {
  try {
    const attempt = object(value);
    const fields = ["accountId", "accountName", "resetId", "title", "key", "hostId"] as const;
    if (
      (attempt.provider !== "codex" && attempt.provider !== "claude") ||
      fields.some((field) => typeof attempt[field] !== "string") ||
      typeof attempt.createdAt !== "number"
    )
      return undefined;
    return attempt as ResetAttempt;
  } catch {
    return undefined;
  }
}

export const redemptionKey = (provider: Provider, accountId: string) => `${provider}\u0000${accountId}`;

export class ResetRedemptions {
  private readonly states = new Map<string, ResetRedemption>();
  private value: ReadonlyMap<string, ResetRedemption> = new Map();
  constructor(
    private readonly storage: Storage | undefined,
    private readonly send: ResetSend,
    private readonly publish: () => void,
    private readonly settled: (provider: Provider) => void,
  ) {
    let saved: unknown[] = [];
    try {
      saved = JSON.parse(storage?.getItem(ledgerKey) ?? "[]");
    } catch {}
    for (const attempt of (Array.isArray(saved) ? saved : []).map(decodeAttempt))
      if (attempt)
        this.states.set(redemptionKey(attempt.provider, attempt.accountId), {
          phase: "unconfirmed",
          attempt,
          message: unconfirmedMessage,
        });
    this.value = new Map(this.states);
  }
  get snapshot() {
    return this.value;
  }
  async use(provider: Provider, accountId: string, accountName: string, offer: ResetOffer, hostId: string) {
    const id = redemptionKey(provider, accountId);
    if (this.attempt(id)) return;
    const attempt: ResetAttempt = {
      provider,
      accountId,
      accountName,
      resetId: offer.id,
      title: offerTitle(offer),
      key: crypto.randomUUID().toLowerCase(),
      hostId,
      createdAt: Date.now(),
    };
    if (!this.admit(id, { phase: "submitting", attempt })) return;
    await this.submit(id, attempt, false);
  }
  async retry(provider: Provider, accountId: string) {
    const id = redemptionKey(provider, accountId);
    const state = this.states.get(id);
    if (state?.phase !== "unconfirmed" && state?.phase !== "retryRefused") return;
    if (!this.admit(id, { phase: "retrying", attempt: state.attempt })) return;
    await this.submit(id, state.attempt, true);
  }
  forget(provider: Provider, accountId: string) {
    const id = redemptionKey(provider, accountId);
    const state = this.states.get(id);
    if (state?.phase !== "retryRefused") return;
    const error = this.write(id, {
      phase: "failed",
      message: "Reset forgotten. Its outcome is still unknown.",
    });
    if (error) this.commit(id, { ...state, message: `Could not forget reset: ${error}` });
  }
  private attempt(id: string) {
    const state = this.states.get(id);
    return state && "attempt" in state ? state.attempt : undefined;
  }
  private admit(id: string, state: ResetRedemption & { attempt: ResetAttempt }) {
    const error = this.write(id, state);
    if (!error) return true;
    const message = `Could not save reset attempt: ${error}`;
    this.commit(
      id,
      state.phase === "retrying"
        ? { phase: "retryRefused", attempt: state.attempt, message: message + unknownOutcome }
        : { phase: "failed", message },
    );
    return false;
  }
  private resolve(id: string, attempt: ResetAttempt, state: ResetRedemption) {
    const error = this.write(id, state);
    if (error)
      this.commit(id, {
        phase: "unconfirmed",
        attempt,
        message: `Could not save the reset result: ${error}`,
      });
  }
  private set(id: string, state: ResetRedemption) {
    const error = this.write(id, state);
    if (error) this.commit(id, state);
  }
  private write(id: string, state: ResetRedemption) {
    const next = new Map(this.states).set(id, state);
    const attempts = [...next.values()].flatMap((entry) => ("attempt" in entry ? [entry.attempt] : []));
    try {
      if (attempts.length > ledgerLimit) throw new Error("Too many unconfirmed resets.");
      if (!this.storage) throw new Error("Browser storage is unavailable.");
      this.storage.setItem(ledgerKey, JSON.stringify(attempts));
    } catch (error) {
      return failure(error);
    }
    this.commit(id, state);
    return undefined;
  }
  private commit(id: string, state: ResetRedemption) {
    this.states.set(id, state);
    this.value = new Map(this.states);
    this.publish();
  }
  private async submit(id: string, attempt: ResetAttempt, retrying: boolean) {
    const path =
      attempt.provider === "codex" ? "accounts/default-codex/resets/redeem" : "claude/accounts/resets/redeem";
    const body =
      attempt.provider === "codex"
        ? { resetId: attempt.resetId, idempotencyKey: attempt.key, generation: 1 }
        : { accountId: attempt.accountId, resetId: attempt.resetId, idempotencyKey: attempt.key };
    let result: ResetSendResult;
    try {
      result = await this.send(attempt.hostId, path, body);
    } catch {
      this.set(id, { phase: "unconfirmed", attempt, message: unconfirmedMessage });
      this.settled(attempt.provider);
      return;
    }
    if (result.status >= 200 && result.status < 300) {
      const outcome = redemptionOutcome(result.body);
      if (!outcome) {
        this.set(id, { phase: "unconfirmed", attempt, message: unconfirmedMessage });
        this.settled(attempt.provider);
      } else if (outcome.refused && retrying)
        this.set(id, { phase: "retryRefused", attempt, message: outcome.message + unknownOutcome });
      else {
        this.resolve(id, attempt, {
          phase: outcome.refused ? "failed" : "completed",
          message: outcome.message,
        });
        if (!outcome.refused) this.settled(attempt.provider);
      }
      return;
    }
    const error =
      typeof result.body === "object" && result.body ? (result.body as { error?: unknown }).error : undefined;
    const code = typeof error === "object" && error ? text((error as { code?: unknown }).code) : undefined;
    const certainty = submissionCertainty(result.status, code);
    if (certainty === "unconfirmed") {
      this.set(id, { phase: "unconfirmed", attempt, message: unconfirmedMessage });
      this.settled(attempt.provider);
      return;
    }
    const message = resetRefusalMessage(code);
    if (!retrying) return this.resolve(id, attempt, { phase: "failed", message });
    this.set(
      id,
      certainty === "refused"
        ? { phase: "retryRefused", attempt, message: message + unknownOutcome }
        : { phase: "unconfirmed", attempt, message },
    );
  }
}
