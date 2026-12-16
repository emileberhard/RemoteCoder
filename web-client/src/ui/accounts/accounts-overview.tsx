import {
  AlertTriangle,
  Circle,
  CircleCheck,
  MoreHorizontal,
  Pencil,
  RotateCw,
  ShieldCheck,
} from "lucide-react";
import { Fragment, useCallback, useEffect, useState } from "react";
import { claudeAutomaticMarks, type UsageAccount } from "../../workspace/account-usage-store";
import {
  budgetReset,
  budgetUsage,
  type ClaudeChoice,
  type CopilotAccount,
} from "../../workspace/router-routes";
import { Dialog } from "../design-system/dialog";
import { IconButton } from "../design-system/icon-button";
import { Menu, MenuItem } from "../design-system/menu";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";
import { AccountResetOffers, OrphanedAccountResets } from "./account-resets";
import { remainingColor, UsageDetailsContent } from "./usage-details";

const capitalized = (text: string) => text.charAt(0).toUpperCase() + text.slice(1);
const availabilityFormat = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" });

function availabilityText(account: UsageAccount): string | undefined {
  if (!account.availability) return undefined;
  const state = capitalized(account.availability);
  return account.availableAt !== undefined && account.availability !== "available"
    ? `${state} until ${availabilityFormat.format(new Date(account.availableAt * 1000))}`
    : state;
}

function copilotAvailabilityText(account: CopilotAccount) {
  return account.availability === "exhausted" && account.availableAt !== undefined
    ? `Exhausted until ${availabilityFormat.format(new Date(account.availableAt * 1000))}`
    : capitalized(account.availability);
}

function SelectionMark({ selected }: { selected: boolean }) {
  return selected ? (
    <CircleCheck size={20} className="account-mark selected" />
  ) : (
    <Circle size={20} className="account-mark" />
  );
}

function CodexAccountRename({ account, close }: { account: UsageAccount; close(): void }) {
  const workspace = useWorkspace();
  const [name, setName] = useState(workspace.codexAccountNickname(account.id) ?? "");
  return (
    <Dialog title="Rename Account" close={close}>
      <form
        className="settings-form"
        onSubmit={(event) => {
          event.preventDefault();
          workspace.renameCodexAccount(account.id, name);
          close();
        }}
      >
        <input
          aria-label="Account name"
          placeholder={workspace.codexAccountDefaultName(account.id) ?? "Codex account"}
          value={name}
          onChange={(event) => setName(event.target.value)}
          autoFocus
        />
        <button type="submit" className="primary">
          Save
        </button>
      </form>
    </Dialog>
  );
}

function CodexAccount({ account, automatic }: { account: UsageAccount; automatic: boolean }) {
  const [renaming, setRenaming] = useState(false);
  return (
    <div className="account-card">
      <div className="account-card-heading">
        <strong>{account.title}</strong>
        {account.id.startsWith("codex:") && !account.id.startsWith("codex:{") && (
          <Menu label={`Options for ${account.title}`} icon={<MoreHorizontal size={16} />}>
            <MenuItem icon={<Pencil size={15} />} onSelect={() => setRenaming(true)}>
              Rename
            </MenuItem>
          </Menu>
        )}
      </div>
      {renaming && <CodexAccountRename account={account} close={() => setRenaming(false)} />}
      {account.plan && <small className="subtle">{capitalized(account.plan)}</small>}
      {automatic && <small className="subtle">Automatic</small>}
      <div className="account-remaining">
        {(["fiveHour", "weekly"] as const).map((kind) => {
          const row = account.rows.find((row) => row.kind === kind);
          return (
            <div key={kind}>
              <small>{kind === "fiveHour" ? "5-hour" : "Weekly"}</small>
              <strong style={{ color: row ? remainingColor(row) : "var(--muted)" }}>
                {row ? `${row.remainingPercent}%` : "—"}
              </strong>
            </div>
          );
        })}
      </div>
      {account.notice && <small className="subtle">{account.notice}</small>}
      <AccountResetOffers provider="codex" account={account} />
    </div>
  );
}

export function AccountsOverview() {
  const workspace = useWorkspace();
  const run = useRun();
  const { accountUsage, geminiUsage, selectedHostId } = useSnapshot();
  const hostChoices = selectedHostId ? workspace.hostProviderChoices(selectedHostId) : undefined;
  const geminiDefault = hostChoices?.geminiRoute === undefined ? undefined : hostChoices;
  const subscription = geminiUsage?.accounts.find((account) => account.id === selectedHostId);
  const chooseGemini = (route: string) =>
    selectedHostId &&
    route !== geminiDefault?.geminiRoute &&
    run(() => workspace.setGeminiRoute(selectedHostId, route));
  const { claude, codex } = accountUsage;
  const refresh = useCallback(
    (interactive: boolean) => {
      run(() => workspace.refreshAccountUsage("claude", interactive));
      run(() => workspace.refreshAccountUsage("codex", interactive));
      if (interactive) run(() => workspace.refreshGeminiQuota());
      run(() => workspace.refreshConversationProviders());
    },
    [workspace, run],
  );
  useEffect(() => refresh(false), [refresh]);
  const choose = (choice: ClaudeChoice) =>
    run(() => workspace.selectAccountRoute({ provider: "claude", choice }));
  const routeName = (route: string, provider: "codex" | "claude") =>
    workspace.accountRouteName(route, provider);
  const selectedAccount = (id: string) => claude.choice?.kind === "account" && claude.choice.id === id;
  const selectedRoute = (route: string) => claude.choice?.kind === "route" && claude.choice.route === route;
  const failed = [claude.error, codex.error].filter((error): error is string => Boolean(error));
  return (
    <>
      <div className="account-heading">
        <h3>Accounts &amp; Usage</h3>
        <IconButton label="Refresh" onClick={() => refresh(true)}>
          <RotateCw size={14} />
        </IconButton>
      </div>
      {claude.accounts.length > 0 && (
        <section className="settings-section account-section">
          <h3>Claude</h3>
          <button
            type="button"
            className="account-choice"
            aria-pressed={claude.choice?.kind === "automatic"}
            disabled={!claude.canSelect}
            onClick={() => choose({ kind: "automatic" })}
          >
            <SelectionMark selected={claude.choice?.kind === "automatic"} />
            <span>Automatic</span>
          </button>
          {claude.accounts.map((account) => (
            <div key={account.id} className="account-card">
              <button
                type="button"
                className="account-choice"
                aria-pressed={selectedAccount(account.id)}
                disabled={!claude.canSelect}
                onClick={() => choose({ kind: "account", id: account.id })}
              >
                <SelectionMark selected={selectedAccount(account.id)} />
                <strong>{account.title}</strong>
                {account.cyberVerified && (
                  <ShieldCheck
                    size={16}
                    className="account-cyber"
                    role="img"
                    aria-label="Cyber Verification Program"
                  >
                    <title>Cyber Verification Program</title>
                  </ShieldCheck>
                )}
                {claudeAutomaticMarks(claude, account.id).length > 0 && (
                  <small className="subtle">{claudeAutomaticMarks(claude, account.id).join(" · ")}</small>
                )}
              </button>
              <div className="account-details">
                <small className="subtle">
                  {[
                    account.plan && capitalized(account.plan),
                    account.shared ? "Shared" : undefined,
                    availabilityText(account),
                  ]
                    .filter(Boolean)
                    .join(" · ")}
                </small>
                <UsageDetailsContent rows={account.rows} notice={account.notice} loading={claude.loading} />
                <AccountResetOffers provider="claude" account={account} />
              </div>
            </div>
          ))}
          {claude.claudeRoutes.map((route) =>
            route === "copilot" && claude.copilot ? (
              <div key={route} className="account-card">
                <button
                  type="button"
                  className="account-choice"
                  aria-pressed={selectedRoute(route)}
                  aria-label={`${routeName(route, "claude")}, ${claude.copilot.account.label}`}
                  disabled={!claude.canSelect}
                  onClick={() => choose({ kind: "route", route })}
                >
                  <SelectionMark selected={selectedRoute(route)} />
                  <strong>{routeName(route, "claude")}</strong>
                </button>
                <div className="account-details">
                  <small className="subtle">
                    {[
                      claude.copilot.account.label,
                      capitalized(claude.copilot.account.plan),
                      copilotAvailabilityText(claude.copilot.account),
                    ].join(" · ")}
                  </small>
                  <UsageDetailsContent
                    rows={claude.copilot.rows}
                    notice={claude.copilot.notice}
                    loading={claude.loading}
                  />
                </div>
              </div>
            ) : (
              <button
                key={route}
                type="button"
                className="account-choice"
                aria-pressed={selectedRoute(route)}
                disabled={!claude.canSelect}
                onClick={() => choose({ kind: "route", route })}
              >
                <SelectionMark selected={selectedRoute(route)} />
                <span>{routeName(route, "claude")}</span>
              </button>
            ),
          )}
        </section>
      )}
      {codex.accounts.length > 0 && (
        <section className="settings-section account-section">
          <div className="account-heading">
            <h3>Codex</h3>
            <small className="subtle">Remaining</small>
          </div>
          {claude.codexRoutes.length > 1 && (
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
                    {routeName(route, "codex")}
                  </option>
                ))}
                {claude.codexRoute !== undefined && !claude.codexRoutes.includes(claude.codexRoute) && (
                  <option value={claude.codexRoute} disabled>
                    {routeName(claude.codexRoute, "codex")}
                  </option>
                )}
              </select>
            </label>
          )}
          {codex.accounts.map((account) => (
            <CodexAccount key={account.id} account={account} automatic={account.id === codex.automatic} />
          ))}
        </section>
      )}
      <OrphanedAccountResets
        accounts={[
          ...claude.accounts.map((account) => ({ provider: "claude" as const, id: account.id })),
          ...codex.accounts.map((account) => ({ provider: "codex" as const, id: account.id })),
        ]}
      />
      {(geminiUsage || geminiDefault) && (
        <section className="settings-section account-section">
          <h3>Gemini</h3>
          {geminiDefault?.antigravity.map((option) => {
            const choice = (
              <button
                type="button"
                className="account-choice"
                aria-pressed={geminiDefault.geminiRoute === option.id}
                onClick={() => chooseGemini(option.id)}
              >
                <SelectionMark selected={geminiDefault.geminiRoute === option.id} />
                <strong>{option.name}</strong>
              </button>
            );
            const usage = option.id === "subscription" ? subscription : undefined;
            if (!usage && !option.budget) return <Fragment key={option.id}>{choice}</Fragment>;
            return (
              <div key={option.id} className="account-card">
                {choice}
                <div className="account-details">
                  {usage?.plan && <small className="subtle">{usage.plan}</small>}
                  {usage && <UsageDetailsContent rows={usage.rows} notice={usage.notice} loading={false} />}
                  {option.budget && (
                    <small className="subtle">
                      {budgetUsage(option.budget)} · {budgetReset(option.budget)}
                    </small>
                  )}
                </div>
              </div>
            );
          })}
          {geminiUsage?.accounts
            .filter((account) => !geminiDefault || account.id !== selectedHostId)
            .map((account) => (
              <div key={account.id} className="account-card">
                <strong>{account.title}</strong>
                <div className="account-details">
                  {account.plan && <small className="subtle">{account.plan}</small>}
                  <UsageDetailsContent rows={account.rows} notice={account.notice} loading={false} />
                </div>
              </div>
            ))}
        </section>
      )}
      {!claude.accounts.length && !codex.accounts.length && !geminiUsage && !geminiDefault && (
        <p className="empty-card">
          {[claude.status, codex.status].some((status) => status === "unread" || status === "loading")
            ? "Loading accounts…"
            : [claude.status, codex.status].includes("failed")
              ? "Accounts unavailable"
              : "No accounts. Accounts are managed in llm-router."}
        </p>
      )}
      {failed.length > 0 && (
        <div className="inline-error">
          <AlertTriangle size={16} />
          <span>Some accounts couldn't be updated. {failed.join(" ")}</span>
        </div>
      )}
    </>
  );
}
