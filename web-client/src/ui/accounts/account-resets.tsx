import { RotateCcw } from "lucide-react";
import type { Provider } from "../../protocol/boundary";
import {
  type AccountResets,
  canUseOffer,
  knownResetCount,
  offerTitle,
  type ResetOffer,
  type ResetRedemption,
  redemptionKey,
  resetsStale,
  resetsUnavailableMessage,
} from "../../workspace/account-resets";
import type { UsageAccount } from "../../workspace/account-usage-store";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";

const dateFormat = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" });
const nowSeconds = () => Date.now() / 1000;

export function AccountResetCount({ resets }: { resets?: AccountResets }) {
  const count = knownResetCount(resets);
  if (count === undefined) return null;
  const stale = resetsStale(resets, nowSeconds());
  return (
    <small className={`account-reset-count ${stale ? "stale" : ""}`}>
      <RotateCcw size={12} aria-hidden="true" />
      {count === 1 ? "1 reset" : `${count} resets`}
      {stale && <span className="visually-hidden">, last known</span>}
    </small>
  );
}

function ResetAttempt({
  provider,
  accountId,
  accountName,
  redemption,
}: {
  provider: Provider;
  accountId: string;
  accountName: string;
  redemption: ResetRedemption;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const attempt = "attempt" in redemption ? redemption.attempt : undefined;
  const submitting = redemption.phase === "submitting" || redemption.phase === "retrying";
  return (
    <div className="account-reset-attempt" aria-live="polite">
      {submitting ? (
        <small className="subtle">Using reset…</small>
      ) : (
        "message" in redemption && <small className="subtle">{redemption.message}</small>
      )}
      {attempt && (redemption.phase === "unconfirmed" || redemption.phase === "retryRefused") && (
        <button
          type="button"
          className="text-button"
          onClick={() =>
            window.confirm(`Use “${attempt.title}” for ${accountName}?`) &&
            run(() => workspace.retryReset(provider, accountId))
          }
        >
          Retry {attempt.title}
        </button>
      )}
      {attempt && redemption.phase === "retryRefused" && (
        <button
          type="button"
          className="text-button destructive"
          onClick={() =>
            window.confirm(`Forget “${attempt.title}” for ${accountName}? Its outcome will stay unknown.`) &&
            workspace.forgetReset(provider, accountId)
          }
        >
          Forget attempt
        </button>
      )}
    </div>
  );
}

export function AccountResetOffers({ provider, account }: { provider: Provider; account: UsageAccount }) {
  const workspace = useWorkspace();
  const run = useRun();
  const { resetRedemptions } = useSnapshot();
  const redemption = resetRedemptions.get(redemptionKey(provider, account.id));
  const { resets } = account;
  const now = nowSeconds();
  const stale = resetsStale(resets, now);
  const unresolved = redemption !== undefined && "attempt" in redemption;
  const use = (offer: ResetOffer) =>
    window.confirm(`Use “${offerTitle(offer)}” for ${account.title}?`) &&
    run(() => workspace.redeemReset(provider, account, offer));
  return (
    <div className="account-resets">
      <AccountResetCount resets={resets} />
      {redemption && (
        <ResetAttempt
          provider={provider}
          accountId={account.id}
          accountName={account.title}
          redemption={redemption}
        />
      )}
      {resets?.state === "known" ? (
        resets.offers === null ? (
          <small className="subtle">Reset details unavailable</small>
        ) : (
          <>
            {resets.offers.length === 0 && resets.available !== 0 && (
              <small className="subtle">No reset offers reported</small>
            )}
            {resets.offers.map((offer) => (
              <div key={offer.id} className="account-reset-offer">
                <div>
                  <span>{offerTitle(offer)}</span>
                  {offer.remaining !== 1 && <small className="subtle">{offer.remaining} left</small>}
                  <small className="subtle">
                    {offer.expiresAt === null
                      ? "Does not expire"
                      : `${offer.expiresAt > now ? "Expires" : "Expired"} ${dateFormat.format(new Date(offer.expiresAt * 1000))}`}
                  </small>
                  {offer.usableNow === false && <small className="subtle">Unavailable now</small>}
                </div>
                <button
                  type="button"
                  className="glass-button"
                  aria-label={`Use ${offerTitle(offer)} for ${account.title}`}
                  disabled={!account.redeemable || stale || unresolved || !canUseOffer(offer, now)}
                  onClick={() => use(offer)}
                >
                  Use
                </button>
              </div>
            ))}
          </>
        )
      ) : (
        <small className="subtle">
          {resets === undefined ? "Resets not loaded" : resetsUnavailableMessage(resets.error, account.title)}
        </small>
      )}
    </div>
  );
}

export function OrphanedAccountResets({
  accounts,
}: {
  accounts: readonly { provider: Provider; id: string }[];
}) {
  const { resetRedemptions } = useSnapshot();
  const known = new Set(accounts.map((account) => redemptionKey(account.provider, account.id)));
  const orphans = [...resetRedemptions.entries()]
    .filter(([key, state]) => !known.has(key) && "attempt" in state)
    .sort(([left], [right]) => left.localeCompare(right));
  if (!orphans.length) return null;
  return (
    <section className="settings-section account-section">
      <h3>Unconfirmed resets</h3>
      {orphans.map(([key, state]) =>
        "attempt" in state ? (
          <div key={key} className="account-card">
            <strong>{state.attempt.accountName}</strong>
            <span>{state.attempt.title}</span>
            <ResetAttempt
              provider={state.attempt.provider}
              accountId={state.attempt.accountId}
              accountName={state.attempt.accountName}
              redemption={state}
            />
          </div>
        ) : null,
      )}
    </section>
  );
}
