import type { UsageRow } from "../../workspace/account-usage-store";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";

const kindOrder: Record<UsageRow["kind"], number> = { fiveHour: 0, weekly: 1, other: 2 };
const resetFormat = new Intl.DateTimeFormat(undefined, {
  hour: "2-digit",
  minute: "2-digit",
  hourCycle: "h23",
});
const resetDayFormat = new Intl.DateTimeFormat(undefined, {
  weekday: "short",
  hour: "2-digit",
  minute: "2-digit",
  hourCycle: "h23",
});

export function remainingColor(row: UsageRow): string {
  if (row.stale) return "var(--muted)";
  if (row.remainingPercent <= 10) return "var(--danger)";
  if (row.remainingPercent <= 25) return "var(--usage-low)";
  return "var(--foreground)";
}
const resetDateFormat = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short" });

export function resetText(resetsAt: number | undefined, now: Date): string | undefined {
  if (resetsAt === undefined) return undefined;
  const date = new Date(resetsAt * 1000);
  const days = Math.round((startOfDay(date) - startOfDay(now)) / 86_400_000);
  const format = days === 0 ? resetFormat : days >= 1 && days <= 6 ? resetDayFormat : resetDateFormat;
  return `Resets ${format.format(date)}`;
}

function startOfDay(date: Date): number {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
}

export function UsageDetailsContent({
  rows,
  notice,
  loading,
}: {
  rows: readonly UsageRow[];
  notice?: string;
  loading: boolean;
}) {
  const ordered = [...rows].sort((a, b) => kindOrder[a.kind] - kindOrder[b.kind]);
  const now = new Date();
  return (
    <>
      {notice && <p className="subtle">{notice}</p>}
      {!ordered.length && !notice && (
        <p className="subtle">{loading ? "Reading usage…" : "Usage unavailable"}</p>
      )}
      {ordered.map((row) => {
        const reset = resetText(row.resetsAt, now);
        return (
          <div key={row.id} className="usage-row">
            <div>
              <span>{row.title}</span>
              <strong style={{ color: remainingColor(row) }}>
                {row.valueText ?? `${row.remainingPercent}% left`}
              </strong>
            </div>
            <span className="usage-bar" style={{ opacity: row.stale ? 0.5 : 1 }}>
              <span style={{ width: `${row.remainingPercent}%`, background: remainingColor(row) }} />
            </span>
            {reset && <small>{reset}</small>}
          </div>
        );
      })}
    </>
  );
}

export function CodexRoutePicker() {
  const workspace = useWorkspace();
  const run = useRun();
  const { claude } = useSnapshot().accountUsage;
  if (claude.codexRoutes.length < 2) return null;
  return (
    <label className="account-route">
      <span>Codex runs on</span>
      <select
        className="settings-select"
        value={claude.codexRoute ?? ""}
        disabled={!claude.canSelect}
        onChange={(event) =>
          run(() => workspace.selectAccountRoute({ provider: "codex", route: event.target.value }))
        }
      >
        {claude.codexRoute === undefined && <option value="" disabled />}
        {claude.codexRoutes.map((route) => (
          <option key={route} value={route}>
            {workspace.accountRouteName(route, "codex")}
          </option>
        ))}
        {claude.codexRoute !== undefined && !claude.codexRoutes.includes(claude.codexRoute) && (
          <option value={claude.codexRoute} disabled>
            {workspace.accountRouteName(claude.codexRoute, "codex")}
          </option>
        )}
      </select>
    </label>
  );
}
