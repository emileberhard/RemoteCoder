import type { ConnectionState } from "../gateway";

export type HostAvailability = Readonly<{
  hostName: string;
  status: ConnectionState;
  error?: string;
  lastSeen?: number;
}>;
export type HostProblem = Readonly<{ text: string; detail?: string }>;

const timeFormat = new Intl.DateTimeFormat(undefined, {
  hour: "2-digit",
  minute: "2-digit",
  hourCycle: "h23",
});
const dayFormat = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short" });

function seenTime(seen: number, now: number): string {
  const date = new Date(seen);
  const time = timeFormat.format(date);
  return date.toDateString() === new Date(now).toDateString() ? time : `${dayFormat.format(date)} ${time}`;
}

export function isHostUnavailable(host: Pick<HostAvailability, "status" | "error">): boolean {
  return host.status === "reconnecting" || (host.status === "disconnected" && host.error !== undefined);
}

export function hostProblem(host: HostAvailability, now: number): HostProblem | undefined {
  if (!isHostUnavailable(host)) return undefined;
  return {
    text:
      host.lastSeen === undefined
        ? `Can't reach ${host.hostName}`
        : `Can't reach ${host.hostName} since ${seenTime(host.lastSeen, now)}`,
    detail: host.error,
  };
}
