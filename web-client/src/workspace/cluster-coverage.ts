import { array, object } from "../protocol/boundary";
import { isHostUnavailable } from "./host-presentation";
import type { HostState } from "./host-services";

export type CoverageState =
  | "ok"
  | "unreachable"
  | "unsupported"
  | "stale"
  | "unknown"
  | "refused"
  | "unavailable";
export type ClusterCoverage = Readonly<{
  hostId: string;
  name?: string;
  state: CoverageState;
  since?: number;
}>;

const states = new Set<string>([
  "ok",
  "unreachable",
  "unsupported",
  "stale",
  "unknown",
  "refused",
  "unavailable",
]);
const seenFormat = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" });

export function parseCoverage(value: unknown): ClusterCoverage[] {
  return array(value ?? [], 64).flatMap((entry) => {
    const member = object(entry);
    if (typeof member.hostId !== "string") return [];
    const state = typeof member.state === "string" && states.has(member.state) ? member.state : "unknown";
    const since = typeof member.since === "string" ? Date.parse(member.since) : Number.NaN;
    return [
      {
        hostId: member.hostId,
        name: typeof member.name === "string" ? member.name : undefined,
        state: state as CoverageState,
        since: Number.isNaN(since) ? undefined : since,
      },
    ];
  });
}

export function hostCoverage(hosts: readonly HostState[]): ClusterCoverage[] {
  return hosts.map((state) => ({
    hostId: state.host.id,
    name: state.host.name,
    state:
      state.host.credentialStatus === "unavailable"
        ? "refused"
        : state.status === "connected"
          ? "ok"
          : isHostUnavailable(state)
            ? "unreachable"
            : "unknown",
    since: state.status === "connected" ? undefined : state.lastSeen,
  }));
}

export function coverageStatus(member: ClusterCoverage) {
  switch (member.state) {
    case "ok":
      return "OK";
    case "unreachable":
      return member.since === undefined
        ? "Unreachable"
        : `Unreachable · last seen ${seenFormat.format(new Date(member.since))}`;
    case "unsupported":
      return "Too old";
    case "stale":
      return "Incomplete";
    case "unknown":
      return "Unknown";
    case "refused":
      return "Refused";
    case "unavailable":
      return "Unavailable";
  }
}
