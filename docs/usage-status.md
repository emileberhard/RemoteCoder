# Subscription usage

Managed Codex usage comes from the shared router inventory. Standalone Codex uses the native runtime. Claude account
inventory, subscription selection and reset redemption below require an
explicitly configured router. Without one, native Claude chat remains available
and router-only usage stays unavailable.

The drawer's floating header shows Claude and Codex usage rings in one glass
capsule, each for its selected subscription. Selection is independent of the
current chat or host. **All Accounts** in the
ring's account menu and Settings → Accounts show the complete
[account directory](provider-accounts.md), deduplicating matching Codex
subscriptions across hosts and matching Claude router account IDs. Hosts configured for the same router
share that inventory; its newest successful list replaces the Claude directory
wholesale, including membership, credentials and usage. The ring's outer arc is
always the **remaining** percentage of
the account's overall weekly limit. An inner arc shows the 5-hour limit's
remaining percentage only while that limit is on pace to run out before it
resets: less than 60% remains, and the average drain from the window's start
(reset minus five hours) to the sample's `observedAt`, projected forward, reaches
zero before the reset. Its color follows how early the projected run-out is,
sweeping hue from lime just before the reset through orange
to alert red at two hours or more ahead (`UsageRunOutWarning`); mixing colors
instead desaturates the middle of the range into mustard; VoiceOver states that lead time. The ring
carries no text: the provider's logo sits in its centre. Tapping it refreshes usage and opens a
compact popover: the provider's account selector, then each limit's
remaining percentage,
capacity bar and reset time. Text appears beyond that only when usage is stale
or the account is not ready. Model-specific limits remain in details and do not
replace the overall circle. All Accounts closes the popover before presenting
its sheet, so the two never stack.

The overview uses compact numeric summaries with explicit 5-hour and weekly
labels. Details use native capacity gauges, always in the same remaining
direction. Healthy values use the primary label color; low remaining values use
amber (11–25%, the `UsageLow` asset with dark and high-contrast variants) or red
(0–10%). Amber avoids reusing Claude's orange brand color for a warning. Details,
the overview and VoiceOver carry the exact numbers, so color never carries the
value alone. Stale samples use secondary styling, a dimmed logo and explicit
last-known or unavailable status. Missing summary windows use an em dash with
“Not reported” for VoiceOver, and a circle without any overall window is dashed
with a dimmed logo.

The logos are template vector assets (`ClaudeMark`, `CodexMark`, `CopilotMark`)
tinted in code with each provider's brand color: Claude `#D97757`, Codex the
`#F4F6FF`→`#C4D3FF`→`#7A9DFF` gradient, Copilot the primary label color. The
Claude path is from Simple Icons 16.32.0 (CC0-1.0); the Codex path is from Lobe
Icons (`@lobehub/icons-static-svg` 1.95.0, MIT, LobeHub); the Copilot path is
Primer Octicons' `copilot-24` as packaged in Simple Icons 16.32.0 (MIT, GitHub).
Each SVG records its source. Codex slots are classified by their reported window duration, never by
a primary/secondary assumption.

Gemini 4 Neon's weekly and 5-hour quota come from the gateway that runs
Antigravity (`host-daemon-rs/AGENTS.md`, *Antigravity provider*, Quota). Its
status object carries `quota: {windows, error, revision}`: absent from a
gateway that predates quota, `windows: null` until the first read, and the
last good windows kept beside the error of a failed read. `revision` counts
the gateway's finished reads. Each host's latest status lives on
`ChatTargetModel.antigravityStatus`, fed by the `daemon/ready` snapshot,
`antigravity/status/changed` pushes and refresh replies, and cleared on
disconnect. A reply and a push travel separately, so
`AntigravityStatus.replaces(_:)` drops a status with a lower `revision` than
the held one; a refresh reply that predates a failed read can neither clear
its error nor wipe the first read's windows. The
Gemini ring follows Claude and Codex in the drawer header on iPhone and Mac.
It shows the connected host with the newest reading and is hidden while no
connected host reports a quota. A failed read dims the ring and rows, since
for Gemini stale means the last read failed rather than that the value is
old. `GeminiQuotaTimeline` re-renders the ring and rows at each reset date,
and `AccountUsageWindow.settled(at:)` then shows that window full. Its explicit
schedule starts with the present: when every entry lies in the future,
SwiftUI's first render reports the first one as `context.date` and never fires
it, which showed an active 5-hour window as already reset. It ends with
`.distantFuture` because the schedule's last entry never fires either. The
browser settles the same windows and republishes at the next reset.
Opening Accounts reads Gemini status. Pulling to refresh, tapping the Gemini
ring and choosing Refresh usage await a new quota read. Connecting,
foregrounding and `AccountDirectory`'s account loop never request a read. Against a gateway without `antigravity/quota/refresh`, the
call falls back to `antigravity/status` (`docs/compatibility-register.md`).

Accounts lists each host whose gateway reports Antigravity enabled, with the
Google plan tier but never the account, and that host's quota rows, the
failed read's reason, "Not checked yet" before the first read, or "Quota not
reported" when the host answered with a status that has no quota. A host it
could not reach or read shows no quota claim, and any quota rows it still
holds are dimmed as stale. One line names an account problem: a
setup failure with its reason, the model missing from the account, or not
checked yet. A host that serves Antigravity, or one Accounts already showed,
keeps its row until its gateway reports Antigravity disabled or rejects the
status read as unsupported. A failed read shows as unreachable when no answer
arrived and as unreadable when the gateway answered with an error or a
malformed status. Only the latest refresh publishes. A chat's context use
reaches the existing indicator from ACP `usage_update`.

## Refresh contract

Opening a view reads the latest account directory. A ring tap, Refresh, or
pull requests a new observation, even during an older read. The router owns
automatic reuse for routed accounts. The Codex ring and details request every
managed login through one gateway, including logins used by no host. Accounts
requests all providers together. Standalone Codex and Gemini use their host.
Only verified matching accounts share an explicit quota request. Keep host
availability separate. A failed check preserves eligible last-known values
with their original observation time. Use the quota plan when reported.
Deploy a router supporting scoped refresh and observation times before
deploying the gateway.

## Provider health

Each gateway reports every provider as `ready`, `fallback` (Codex turns run on
a gateway fallback route such as Copilot because the subscription path fails)
or `unavailable`, with a one-line reason unless ready, in `daemon/ready` and in
`gateway/providerHealth` whenever it changes. `ChatTargetModel.providerHealth`
holds the latest value for its host and the rings read the selected host's. A
gateway that reports nothing leaves health unknown, and the app shows nothing.
Replayed notifications never change it, because every connection's
`daemon/ready` carries the current value, and losing the connection clears it
back to unknown.

- A broken (`fallback` or `unavailable`) provider's ring dims its logo and adds
  a small warning badge. Its popover states the reason in one line, and
  VoiceOver reads the reason before the usage.
- The model picker keeps every model and marks the broken provider's with a
  warning symbol: every model of an unavailable provider, and during fallback
  only native Codex models, not those of an external `modelProvider`.
- One warning line below the composer's model controls covers the selected
  model. During fallback a new chat on a native Codex model reads "New chats
  run on Copilot": new Codex conversations start on the fallback route and stay
  there. An existing native Codex conversation keeps its subscription provider,
  so it shows the reason, and its turns fail until the subscription recovers.
  An unavailable provider shows the reason everywhere.
- A Codex conversation records its `modelProvider` from `thread/start`,
  `thread/resume` and history (`ThreadModelProvider`). One whose provider is
  not native (`openai`) reads "Runs on Copilot" (the id, capitalized) whatever
  the health, and its picker offers that provider's models. The picker and
  composer show the model the thread reports (`Thread.model`) rather than the
  native model the chat was started with; a model the catalog does not list
  gets a name from its id (`copilot/gemini-4-argon` reads "Gemini 4 Argon ·
  Copilot"). Sends carry that id, and the gateway accepts native names too.
- While the preferred new-chat provider is unavailable, a new chat whose model
  was not chosen starts on a working provider's default model, and the warning
  line shows the unavailable provider's reason. When no working provider has a
  visible model, the default stays. Health changes re-resolve such a chat, so
  it returns once the provider recovers. Existing conversations never change
  provider, and the stored preference stays unchanged.
- A native request refused with `providerUnavailable` reads as its reason,
  including as a send error.
- History reads treat a Codex `providerUnavailable` like a gateway restart
  (`GatewayHistoryService.defersRead`): the conversation list keeps its cached
  rows without an error and refreshes on the next connection, and an open
  chat shows no alert; its failed history edge retries on reconnect.

## Ownership and recovery

In router mode, Claude authentication and subscription selection belong to llm-router. The
gateway proxies its private accounts API using the shared router transport.
Five-hour and seven-day observations map to 300-minute and 10,080-minute usage
windows; utilization becomes used percentage, capped at 100. Each router
`model_limits` entry, such as Fable's weekly allowance, becomes a window with
its `model`, labeled by model and group ("Fable weekly"); session and weekly
groups get the matching duration and the entry's own `observedAt`, so a model
row turns stale on its own when neither response headers nor usage reads refresh it. Missing windows
remain absent; unknown or malformed model limits add none and never fail the
directory. A model window is shown with its own label and never
counts as the account's 5-hour or weekly limit. The router's observed plan
tier (such as `max_20x`) replaces the configured plan in the label ("Max 20x"). The app derives staleness from `observedAt`: no observation or
one older than 15 minutes is stale, including while a displayed sample ages.
Native stream token/context observations remain canonical.

Tapping the Claude ring explicitly refreshes router usage. The selector lists
each account's label, plan, shared marker, remaining usage and availability.
**Automatic** follows the router's general choice for families without scoped
limits, and its per-family choice for families such as Fable. The gateway maps
`claude.models` into optional directory `models` entries with `model`, nullable
`automatic`, and nullable Unix-seconds `availableAt`. Unknown account IDs fail
the directory mapping. An absent `models` key stays absent (unknown); an empty
array means no scoped choices. A null family choice means no account can serve
that family, with its earliest return time when known.

The Codex subscription popover and Claude Automatic share one comparison
layout. With multiple Codex subscriptions the ring keeps the selected login’s
weekly allowance. The comparison uses the same workspace grouping and names as
Accounts, with missing windows shown as dashes. A single login keeps its gauges.
External routes keep their own budgets or unavailable status.

With Claude Automatic and multiple accounts, known model choices show every account
in the popover with remaining 5-hour, Week and model-family columns. Missing
windows show an em dash, announced as "Not reported"; low and stale values keep
the existing usage styling. Rows stack at accessibility sizes or when the grid
does not fit. The family's chosen account carries its name; the general account
is marked "Others" only when a family uses another account or has no account.
When every family uses the general account, that account is marked only
"Automatic", just as when there are no scoped choices. The overview uses the
same routing marks. For each family with no account, a secondary line below the
grid or stacked rows says it is used up on every account, with its return time
when known. These lines are sorted by model. Unavailable popover rows show their return
time, or availability when that time is unknown. Older routers and gateways that
omit model choices retain the single-account Automatic popover. Explicit account,
Copilot and OpenRouter views are unchanged.

Choosing an account stores RemoteCoder's router preference, which both hosts
share and new Claude requests use immediately. The ring shows the preferred
account, or the automatic choice when there is none. A preference change uses
the most recent responding route, checking other hosts when it is unavailable.
A lost response triggers an immediate read to confirm the router's actual
preference; it never repeats the mutation. If that read fails or does not
confirm the requested preference, the error remains visible. Credentials and
account-wide availability come from the router. Exhausted 5-hour or weekly
windows report `exhausted` with `availableAt`; `cooling` still decodes from older
routers. Model exhaustion stays separate from account-wide availability.

The Claude and Codex pickers use the route options advertised by llm-router.
Automatic keeps the existing routing policy. Explicit overrides choose the
inference provider, and the Claude picker retains the individual account choices.
Copilot shows the seat's monthly budget, dollars left, and reset when reported.
Routes without a usage observation show unavailable usage. Older routers and
gateways keep their existing choices.
`/health` starts no Claude process or quota probe, and unavailable usage is
never synthesized as zero.
See [Provider accounts](provider-accounts.md#claude-router-and-profile-migration).

## Usage resets

The gateway reports each subscription's reset count and offers separately from
usage windows. Unknown, unavailable and fetched-empty observations remain
distinct; counts come from the provider rather than the offer-list length.
Codex resets expire with its usage windows and are cleared from persisted cache
on gateway restart. Malformed reset data affects only that account's resets.

A redemption uses one idempotency key for the exact account and offer. The
gateway submits once; a known outcome remains known even if the follow-up
refresh fails. The app classifies every failure as not submitted, unconfirmed
or refused (`ResetSubmissionCertainty`). Connect failures and the gateway's
pre-dispatch answers (409 `redeem_in_progress` or `redeem_unconfirmed_pending`,
429 `accounts_busy` and the 503 gateway-unavailable codes, `router_retry_later`
included) mean this call submitted nothing, as does 502 `router_unauthorized` (that gateway's own router
key). Only the gateway's specific refusals (404 `account_not_found`, 409
`reset_account_unbound` or `reset_account_changed`, 503
`reset_credential_unavailable`, 400 `invalid_request`) are definite. Every
other response, including 504 `redeem_unconfirmed`, the generic
`router_request_refused`, unknown codes and bodies without a gateway error, and
a possibly submitted transport failure is unconfirmed. After a timeout or connection loss following submission, retrying the same key
through either host is safe: configured routes use the same account owner and the
providers deduplicate by key. A fresh attempt uses a new key.

Every attempt is submitted through the configured gateways in order: connected
ones first, then the attempt's own host. It moves to the next gateway with the
same key when that gateway submitted nothing or left the outcome unconfirmed.
A definite refusal stops there. Once any gateway left the outcome unconfirmed,
a later refusal, thrown or a `refused` outcome, leaves the attempt unconfirmed.
Codex refreshes each verified subscription after an effective or unconfirmed
outcome. Claude starts
a Claude-only router refresh after returning the outcome. Refresh completion
can lag the response; the gateway does not invent refilled usage.

The selected account's popover and Settings → Accounts show the provider's
available reset count alongside usage. The count is never derived from the offer
list: a provider may report only a count or cap its details. An unobserved
`resets: null` and an unavailable observation show no count. `offers: null`
means details are unknown; an empty list means details were read and no offers
were reported. A null offer expiry means it does not expire.

Each account's details list reset offers by title and expiry. Use asks for
confirmation naming that account and offer; stale samples, expired, depleted or
explicitly unusable offers cannot be used. Claude's router marks only its next
redeemable grant usable. Claude reset freshness comes from reset state and its
own `observedAt`, with observations older than 15 minutes stale; inference
credentials and inference usage timestamps do not gate reset eligibility.
Opening the overview or Claude details reads the inventory. The
router owns provider-read throttling. Sign-in failures
name the account and ask for an agent to reconnect its router grant.

`AccountDirectory` owns Codex redemption and `RouterAccountDirectory` owns
Claude redemption, independently of account preference selection. Their
`AccountResetRedemptions` saves one unresolved attempt per subscription in a
device-local provider ledger before submission. It records the account name,
offer, idempotency key, preferred gateway host, exact gateway account ID and
creation time. Persisted and submitted keys use the same lowercase UUID string.
Retry keeps the account, offer and key and may reach the router through any
configured gateway that lists the account. Within one gateway, route failover
retains its mutation rule: fail over only when the request provably never
reached the gateway. Codex uses `default-codex`, including retries restored from
retired enrollment endpoints, without a refresh precheck.

An unconfirmed attempt created within the last ten minutes resumes by itself
with the same key on each foreground account refresh (never the refresh that
follows an outcome) that was not cancelled and started after the last time
foreground work stopped: Codex before
and after its host reads, Claude after its router read. A same-key retry cannot
spend a second credit and the ten-minute window bounds the retries, so an app restart or connection loss finishes the redemption without a second
credit. Older attempts and attempts saved before creation times were recorded
wait for Retry. A retry that no gateway submitted leaves the attempt unconfirmed
rather than turning it into a refusal. The app log records each submission,
each gateway that failed it, and its outcome.

A fresh attempt that every gateway left unsubmitted fails and frees the offer;
`reset_account_changed` and other definite refusals do too. A retry whose
account is missing from a loaded inventory is refused and offers Forget; while
inventory is still unknown it stays unconfirmed. An unconfirmed
attempt offers Retry and blocks another reset. A definitely refused retry keeps same-key Retry available and adds
Forget attempt. Account absence, reconnection and host configuration changes
cancel an in-flight call while retaining same-key Retry; they do not decide its
outcome. A retry to a missing account or host can then offer Forget.
Forget attempt removes the persisted attempt after confirmation that its original
outcome stays unknown. Orphaned attempts remain accessible in the overview until
forgotten; resolved presentation state is pruned with directory membership.

An in-flight attempt holds the platform's bounded background-execution assertion
and survives scene backgrounding. Termination, system execution expiry or
retirement of its own host cancels it without losing the saved key. Changes to
other hosts leave it running. A provider result never changes allowances
optimistically. Every outcome requests fresh usage; Codex checks each
verified subscription, and Claude refresh waits for an active preference selection
without canceling it.

## Presentation and validation

Normal text sizes use fitted provider popovers. Accessibility sizes use a large,
scrollable sheet with stacked headings and values. Account summaries also stack
at accessibility text sizes. Rings have account-specific semantic labels,
bounded scaling, and reduced-motion-aware value changes.

For simulator UI checks requiring Keychain, build with normal simulator signing
(`CODE_SIGNING_ALLOWED=YES`, simulator identity `-`) through XcodeBuildMCP.
An unsigned test-host bundle installed standalone lacks the generated application
identity and can report Keychain -34018. Do not bypass credential storage or
hand-resign a copied app to mask that failure. The test runner’s unsigned unit
suite is a different execution path from the signed standalone app.

Build/test source and receipts are owned by `scripts/remote-build.py`. Keep
source mirrors and DerivedData under their worktree lease; only one installer
owns the physical device. Disk-space admission failures require restoring actual
free space, not weakening the gateway’s 2 GiB upload reserve.
