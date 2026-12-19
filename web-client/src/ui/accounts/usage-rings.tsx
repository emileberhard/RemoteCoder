import { AlertTriangle, ChevronsUpDown, Users } from "lucide-react";
import type { ReactNode } from "react";
import { providerNames } from "../../protocol/agent-provider";
import type { Provider } from "../../protocol/boundary";
import type { ProviderUsage, UsageRow } from "../../workspace/account-usage-store";
import { providerReason } from "../../workspace/provider-health";
import { type ClaudeChoice, copilotMenuTitle } from "../../workspace/router-routes";
import { useAnchoredPopover } from "../design-system/anchored-popover";
import { Menu, MenuChoice, MenuItem } from "../design-system/menu";
import { ProviderMark } from "../design-system/provider-mark";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";
import { AccountResetCount } from "./account-resets";
import { UsageComparison } from "./usage-comparison";
import { CodexRoutePicker, remainingColor, resetText, UsageDetailsContent } from "./usage-details";

type Hsb = readonly [hue: number, saturation: number, brightness: number];
const lime: Hsb = [80, 0.85, 0.92];
const orange: Hsb = [32, 1, 1];
const alert: Hsb = [3, 0.82, 1];

function css([hue, saturation, brightness]: Hsb): string {
  const lightness = brightness * (1 - saturation / 2);
  const hslSaturation =
    lightness === 0 || lightness === 1 ? 0 : (brightness - lightness) / Math.min(lightness, 1 - lightness);
  return `hsl(${hue} ${hslSaturation * 100}% ${lightness * 100}%)`;
}
function runOutColor(severity: number): string {
  const [from, to, fraction] =
    severity < 0.5 ? [lime, orange, severity * 2] : [orange, alert, (severity - 0.5) * 2];
  const blend = (index: 0 | 1 | 2) => from[index] + (to[index] - from[index]) * fraction;
  return css([blend(0), blend(1), blend(2)]);
}

function Ring({ row, color, radius }: { row?: UsageRow; color: string; radius: number }) {
  const circumference = 2 * Math.PI * radius;
  return (
    <g style={{ color }}>
      <circle className={`usage-ring-track ${row ? "" : "unknown"}`} r={radius} />
      {row && (
        <circle
          className="usage-ring-value"
          r={radius}
          strokeDasharray={circumference}
          strokeDashoffset={circumference * (1 - row.remainingPercent / 100)}
          opacity={row.stale ? 0.5 : 1}
        />
      )}
    </g>
  );
}

function UsageRings({
  provider,
  usage,
  broken,
}: {
  provider: Provider;
  usage: ProviderUsage;
  broken: boolean;
}) {
  const { weekly, innerRing } = usage;
  const warning = innerRing?.runOutWarning;
  return (
    <span className="usage-rings">
      <svg viewBox="-18 -18 36 36" aria-hidden="true">
        <Ring row={weekly} color={weekly ? remainingColor(weekly) : "var(--muted)"} radius={16.5} />
        {innerRing && warning && (
          <Ring
            row={innerRing}
            color={innerRing.stale ? "var(--muted)" : runOutColor(warning.severity)}
            radius={12.5}
          />
        )}
      </svg>
      <span className="usage-ring-mark" style={{ opacity: broken ? 0.3 : weekly && !weekly.stale ? 1 : 0.5 }}>
        <ProviderMark provider={provider} />
      </span>
      {broken && (
        <span className="usage-ring-badge">
          <AlertTriangle />
        </span>
      )}
    </span>
  );
}

function ringAccessibilityValue(usage: ProviderUsage): string {
  const rows = [usage.weekly, usage.innerRing].filter((row): row is UsageRow => Boolean(row));
  if (!rows.length) return "Unavailable";
  return rows
    .map((row) => `${row.title}: ${row.remainingPercent} percent left${row.stale ? ", last known" : ""}`)
    .join(". ");
}

function UsageDetails({
  provider,
  usage,
  header,
  content,
  showAccounts,
}: {
  provider: Provider;
  usage: ProviderUsage;
  header?: ReactNode;
  content?: ReactNode;
  showAccounts(): void;
}) {
  const account = usage.account;
  const now = new Date();
  const compare = provider === "codex" && usage.accounts.length > 1;
  return (
    <div className="usage-details">
      {header ?? (
        <button type="button" className="usage-account" onClick={showAccounts}>
          <ProviderMark provider={provider} />
          <span>
            {provider === "antigravity"
              ? [providerNames.antigravity, account?.plan].filter(Boolean).join(" · ")
              : (account?.title ?? providerNames[provider])}
          </span>
          <Users size={14} />
        </button>
      )}
      {provider === "codex" && <CodexRoutePicker />}
      {usage.error && <p className="error">{usage.error}</p>}
      {!content && provider !== "antigravity" && <AccountResetCount resets={account?.resets} />}
      {content ??
        (compare ? (
          <>
            {account?.rows.map((row) => {
              const reset = resetText(row.resetsAt, now);
              return (
                reset && (
                  <small className="subtle" key={row.id}>
                    {row.title} · {reset}
                  </small>
                )
              );
            })}
            <UsageComparison usage={usage} />
          </>
        ) : (
          <UsageDetailsContent rows={account?.rows ?? []} notice={account?.notice} loading={usage.loading} />
        ))}
    </div>
  );
}

function UsageRingButton({
  provider,
  usage,
  showAccounts,
}: {
  provider: Provider;
  usage: ProviderUsage;
  showAccounts(): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const { id, trigger, surface } = useAnchoredPopover("center");
  const { codexRoute } = useSnapshot().accountUsage.claude;
  const onCopilot = provider === "codex" && codexRoute === "copilot";
  const openAccounts = () => {
    surface.current?.hidePopover();
    showAccounts();
  };
  const name = onCopilot ? "Copilot" : providerNames[provider];
  const brokenReason = providerReason(workspace.selectedHost?.providerHealth?.get(provider));
  const refresh = () =>
    run(() =>
      provider === "antigravity"
        ? workspace.refreshGeminiQuota(usage.account?.id)
        : workspace.refreshAccountUsage(onCopilot ? "claude" : provider, true),
    );
  return (
    <>
      <button
        ref={trigger}
        type="button"
        className="usage-ring-button"
        title={`Show ${name} usage`}
        aria-label={`${name} usage, ${usage.account?.title ?? "no account selected"}`}
        aria-description={[brokenReason, ringAccessibilityValue(usage)].filter(Boolean).join(". ")}
        popoverTarget={id}
        onClick={refresh}
        onContextMenu={(event) => {
          event.preventDefault();
          refresh();
        }}
      >
        <UsageRings provider={provider} usage={usage} broken={brokenReason !== undefined} />
      </button>
      <div
        ref={surface}
        id={id}
        popover="auto"
        className="popover-surface"
        role="dialog"
        aria-label={`${name} usage`}
      >
        {brokenReason && <p className="provider-health-reason">{brokenReason}</p>}
        {provider === "claude" ? (
          <ClaudeUsageDetails showAccounts={openAccounts} />
        ) : (
          <UsageDetails provider={provider} usage={usage} showAccounts={openAccounts} />
        )}
      </div>
    </>
  );
}

function ClaudeUsageDetails({ showAccounts }: { showAccounts(): void }) {
  const usage = useSnapshot().accountUsage.claude;
  const workspace = useWorkspace();
  const run = useRun();
  const routeName = (id: string) => workspace.accountRouteName(id, "claude");
  const choice = usage.choice;
  const title =
    choice === undefined
      ? "Choose Account"
      : choice.kind === "automatic"
        ? "Automatic"
        : choice.kind === "route"
          ? routeName(choice.route)
          : (usage.account?.title ?? "Choose Account");
  const copilot = choice?.kind === "route" && choice.route === "copilot" ? usage.copilot : undefined;
  const select = (choice: ClaudeChoice) =>
    run(() => workspace.selectAccountRoute({ provider: "claude", choice }));
  return (
    <UsageDetails
      provider="claude"
      usage={usage}
      header={
        <Menu
          label="Claude account"
          className="usage-account"
          align="start"
          icon={
            <>
              <ProviderMark provider="claude" />
              <span>{title}</span>
              <ChevronsUpDown size={14} />
            </>
          }
        >
          <MenuChoice
            selected={choice?.kind === "automatic"}
            disabled={!usage.canSelect}
            onSelect={() => select({ kind: "automatic" })}
          >
            Automatic
          </MenuChoice>
          {usage.accounts.map((account) => (
            <MenuChoice
              key={account.id}
              selected={choice?.kind === "account" && choice.id === account.id}
              disabled={!usage.canSelect}
              onSelect={() => select({ kind: "account", id: account.id })}
            >
              {account.title}
              {account.id === usage.automatic ? " · Automatic" : ""}
            </MenuChoice>
          ))}
          {usage.claudeRoutes.map((route) => (
            <MenuChoice
              key={route}
              selected={choice?.kind === "route" && choice.route === route}
              disabled={!usage.canSelect}
              onSelect={() => select({ kind: "route", route })}
            >
              {route === "copilot" && usage.copilot
                ? copilotMenuTitle(usage.copilot.account, routeName(route))
                : routeName(route)}
            </MenuChoice>
          ))}
          {choice?.kind === "route" && !usage.claudeRoutes.includes(choice.route) && (
            <MenuChoice selected disabled onSelect={() => undefined}>
              {routeName(choice.route)}
            </MenuChoice>
          )}
          <hr />
          <MenuItem icon={<Users size={16} />} onSelect={showAccounts}>
            All Accounts
          </MenuItem>
        </Menu>
      }
      content={
        copilot ? (
          <UsageDetailsContent rows={copilot.rows} notice={copilot.notice} loading={usage.loading} />
        ) : choice?.kind === "route" && choice.route !== "anthropic" ? (
          <UsageDetailsContent rows={[]} notice="Usage unavailable" loading={usage.loading} />
        ) : usage.accounts.length > 1 &&
          (choice?.kind === "automatic" || (choice?.kind === "route" && choice.route === "anthropic")) &&
          usage.models !== undefined ? (
          <UsageComparison usage={usage} />
        ) : undefined
      }
      showAccounts={showAccounts}
    />
  );
}

export function UsageRingsControl({ showAccounts }: { showAccounts(): void }) {
  const { accountUsage, geminiUsage } = useSnapshot();
  const { codex, claude } = accountUsage;
  const workspace = useWorkspace();
  const route = claude.codexRoute;
  const copilot = route === "copilot" ? claude.copilot : undefined;
  const codexRing: ProviderUsage =
    route && route !== "subscription" && route !== "chatgpt"
      ? {
          provider: "codex",
          status: claude.status,
          loading: claude.loading,
          accounts: [],
          error: claude.error,
          account: {
            id: route,
            title: workspace.accountRouteName(route, "codex"),
            rows: copilot?.rows ?? [],
            notice: copilot?.notice,
            targets: [],
          },
          weekly: copilot?.rows[0],
        }
      : codex;
  return (
    <span className="usage-capsule">
      <UsageRingButton provider="claude" usage={accountUsage.claude} showAccounts={showAccounts} />
      <UsageRingButton provider="codex" usage={codexRing} showAccounts={showAccounts} />
      {geminiUsage && (
        <UsageRingButton provider="antigravity" usage={geminiUsage} showAccounts={showAccounts} />
      )}
    </span>
  );
}
