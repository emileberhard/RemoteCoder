import { ShieldCheck } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import {
  type AccountUsageSnapshot,
  automaticMarks,
  claudeFamilyTitle,
  type UsageAccount,
  type UsageRow,
} from "../../workspace/account-usage-store";
import { remainingColor } from "./usage-details";

type Comparison = Pick<AccountUsageSnapshot["claude"], "accounts" | "automatic" | "models">;
type Column = Readonly<{ title: string; includes(row: UsageRow): boolean }>;

const todayFormat = new Intl.DateTimeFormat(undefined, {
  hour: "2-digit",
  minute: "2-digit",
  hourCycle: "h23",
});
const laterFormat = new Intl.DateTimeFormat(undefined, {
  month: "short",
  day: "numeric",
  hour: "2-digit",
  minute: "2-digit",
  hourCycle: "h23",
});

function returnTime(timestamp: number): string {
  const date = new Date(timestamp * 1000);
  return (date.toDateString() === new Date().toDateString() ? todayFormat : laterFormat).format(date);
}

function columns(accounts: readonly UsageAccount[]): Column[] {
  const models = [
    ...new Set(accounts.flatMap((account) => account.rows.flatMap((row) => row.model ?? []))),
  ].sort();
  return [
    { title: "5h", includes: (row) => row.model === undefined && row.kind === "fiveHour" },
    { title: "Week", includes: (row) => row.model === undefined && row.kind === "weekly" },
    ...models.map((model) => ({
      title: claudeFamilyTitle(model),
      includes: (row: UsageRow) => row.model === model,
    })),
  ];
}

function Value({ account, column }: { account: UsageAccount; column: Column }) {
  const row = account.rows
    .filter(column.includes)
    .reduce<UsageRow | undefined>(
      (lowest, row) => (lowest && lowest.remainingPercent <= row.remainingPercent ? lowest : row),
      undefined,
    );
  return (
    <strong className="usage-comparison-value" style={{ color: row ? remainingColor(row) : "var(--muted)" }}>
      <span className="visually-hidden">{column.title} allowance: </span>
      <span aria-hidden="true">{row ? `${row.remainingPercent}%` : "—"}</span>
      <span className="visually-hidden">
        {row ? `${row.remainingPercent} percent left${row.stale ? ", last known" : ""}` : "Not reported"}
      </span>
    </strong>
  );
}

function Status({ usage, account }: { usage: Comparison; account: UsageAccount }) {
  if (account.availability && account.availability !== "available") {
    const state = account.availability.charAt(0).toUpperCase() + account.availability.slice(1);
    return account.availableAt === undefined ? (
      <small className="subtle">{state}</small>
    ) : (
      <small className="subtle">
        <span className="visually-hidden">{state} until </span>
        {returnTime(account.availableAt)}
      </small>
    );
  }
  const marks = automaticMarks(usage, account.id);
  return marks.length ? (
    <small className="usage-comparison-marks">
      <span className="visually-hidden">Automatic: </span>
      {marks.join(" · ")}
    </small>
  ) : null;
}

function AccountName({ account }: { account: UsageAccount }) {
  return (
    <span className="usage-comparison-name">
      {account.title}
      {account.cyberVerified && (
        <ShieldCheck size={13} className="account-cyber" role="img" aria-label="Cyber Verification Program">
          <title>Cyber Verification Program</title>
        </ShieldCheck>
      )}
    </span>
  );
}

export function UsageComparison({ usage }: { usage: Comparison }) {
  const table = columns(usage.accounts);
  const grid = useRef<HTMLDivElement>(null);
  const layout = [
    ...usage.accounts.map((account) => account.title),
    ...table.map((column) => column.title),
  ].join("\n");
  const [stackedLayout, setStackedLayout] = useState<string>();
  const stacked = stackedLayout === layout || usage.accounts.some((account) => account.notice);
  useEffect(() => {
    if (stacked) return;
    const element = grid.current;
    if (!element) return;
    const measure = () => {
      if (element.clientWidth > 0 && element.scrollWidth > element.clientWidth) setStackedLayout(layout);
    };
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    measure();
    return () => observer.disconnect();
  }, [layout, stacked]);
  const exhausted = (usage.models ?? [])
    .filter((choice) => choice.automatic === undefined)
    .sort((a, b) => (a.model < b.model ? -1 : a.model > b.model ? 1 : 0));
  return (
    <div className="usage-comparison">
      {stacked ? (
        usage.accounts.map((account) => (
          <section key={account.id} className="usage-comparison-account">
            <strong>
              <AccountName account={account} />
            </strong>
            <Status usage={usage} account={account} />
            {account.notice && <small className="subtle">{account.notice}</small>}
            {table.map((column) => (
              <div key={column.title} className="usage-comparison-line">
                <span className="subtle">{column.title}</span>
                <Value account={account} column={column} />
              </div>
            ))}
          </section>
        ))
      ) : (
        <div
          ref={grid}
          className="usage-comparison-grid"
          style={{ gridTemplateColumns: `auto repeat(${table.length}, auto) auto` }}
        >
          <span aria-hidden="true" />
          {table.map((column) => (
            <span key={column.title} className="subtle usage-comparison-heading" aria-hidden="true">
              {column.title}
            </span>
          ))}
          <span aria-hidden="true" />
          {usage.accounts.map((account) => (
            <div key={account.id} className="usage-comparison-row">
              <AccountName account={account} />
              {table.map((column) => (
                <Value key={column.title} account={account} column={column} />
              ))}
              <span>
                <Status usage={usage} account={account} />
              </span>
            </div>
          ))}
        </div>
      )}
      {exhausted.map((choice) => {
        const reason = `${claudeFamilyTitle(choice.model)} is used up on every account`;
        return (
          <small key={choice.model} className="subtle">
            {choice.availableAt === undefined ? reason : `${reason} until ${returnTime(choice.availableAt)}`}
          </small>
        );
      })}
    </div>
  );
}
