import { object, optionalString } from "../protocol/boundary";
import { type ProviderUsage, presentation, type UsageAccount, usageRows } from "./account-usage-store";
import type { HostState } from "./host-services";
import { type AntigravityCredits, antigravityCredits } from "./router-routes";
import { type UsageWindow, usageWindows } from "./usage-window";

export type AntigravityStatus = Readonly<{
  enabled: boolean;
  steersRunningTurns: boolean;
  health: "ready" | "unavailable" | "unknown";
  plan: string | null;
  modelAvailable: boolean | null;
  error: string | null;
  credits?: AntigravityCredits;
  quota?: Readonly<{ windows: readonly UsageWindow[] | null; error: string | null; revision: number }>;
}>;

function optionalFlag(value: unknown): boolean | null {
  if (value == null) return null;
  if (typeof value !== "boolean") throw new Error("Gateway sent an invalid Gemini flag");
  return value;
}

export function antigravityStatus(value: unknown): AntigravityStatus {
  const status = object(value);
  const enabled = optionalFlag(status.enabled);
  if (enabled === null) throw new Error("Gateway sent a Gemini status without enabled");
  let quota: AntigravityStatus["quota"];
  if (status.quota != null) {
    const raw = object(status.quota);
    if (!Number.isSafeInteger(raw.revision) || Number(raw.revision) < 0)
      throw new Error("Gateway sent an invalid Gemini quota revision");
    quota = {
      windows: raw.windows == null ? null : usageWindows(raw.windows),
      error: optionalString(raw.error),
      revision: Number(raw.revision),
    };
  }
  const credits = status.credits == null ? undefined : object(status.credits);
  return {
    enabled,
    steersRunningTurns: optionalFlag(status.steersRunningTurns) === true,
    health: status.status === "ok" ? "ready" : status.status === "unavailable" ? "unavailable" : "unknown",
    plan: optionalString(status.plan),
    modelAvailable: optionalFlag(status.modelAvailable),
    error: optionalString(status.error),
    quota,
    credits: credits && antigravityCredits(credits.remainingCredits, credits.observedAt),
  };
}

export function replacesAntigravityStatus(incoming: AntigravityStatus, held: AntigravityStatus | undefined) {
  if (!held) return true;
  if (incoming.quota === undefined || held.quota === undefined) return true;
  return incoming.quota.revision >= held.quota.revision;
}

function notice(status: AntigravityStatus): string | undefined {
  if (status.quota?.error) return status.quota.error;
  if (status.health === "unavailable") return status.error ?? "Unavailable";
  if (status.modelAvailable === false) return "Model unavailable on this account";
  if (status.quota?.windows === null) return "Not checked yet";
  return undefined;
}

export function geminiUsage(hosts: readonly HostState[], now: number): ProviderUsage | undefined {
  const accounts = hosts.flatMap((host): UsageAccount[] => {
    const status = host.antigravity;
    if (!status?.enabled || (!status.quota && !status.credits)) return [];
    const windows = (status.quota?.windows ?? []).map((window) =>
      window.resetsAt !== undefined && window.resetsAt <= now
        ? { ...window, usedPercent: 0, resetsAt: undefined }
        : window,
    );
    const observed = windows.flatMap((window) =>
      window.observedAt === undefined ? [] : [window.observedAt],
    );
    const observedAt = observed.length ? Math.max(...observed) : undefined;
    const stale = status.quota?.error != null;
    return [
      {
        id: host.host.id,
        title: host.host.name,
        plan: status.plan ?? undefined,
        targets: [host.target],
        rows: usageRows({ windows, observedAt }, () => stale, now),
        observedAt,
        credits: status.credits,
        notice: notice(status),
      },
    ];
  });
  const latest = accounts.reduce<UsageAccount | undefined>(
    (held, account) =>
      !held ||
      (account.observedAt ?? Number.NEGATIVE_INFINITY) > (held.observedAt ?? Number.NEGATIVE_INFINITY)
        ? account
        : held,
    undefined,
  );
  if (!latest) return undefined;
  return presentation("antigravity", accounts, latest, latest.rows.length ? "ready" : "unread");
}
