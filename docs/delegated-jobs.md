# Delegated jobs

The gateway owns external delegated work on its host. Its installed `agent`
subcommand implements spawn, Continue, messaging, Stop, inspection and caller
capture. Shell command shims add no execution or persistence owner. Native
provider subagents and automation scheduling retain their existing owners.

## Identities and ownership

| Concept | Owner and lifetime |
| --- | --- |
| Agent | Exact provider/home/conversation and immutable origin; outlives jobs |
| Job | One explicit invocation, including automatic recovery and Claude background results |
| Execution binding | Exact input and provider turn; recovery preserves the job and conversation |
| Completion | Immutable final envelope and independent delivery obligation |

`agents::jobs::JobOwner` coordinates the lifecycle; `JobStore` commits private
records under `agent-jobs/v1/`. The gateway adapters use the existing Codex turn
ledger and Claude supervisor. They do not introduce another daemon, observer,
scheduler, provider transcript or account owner. `wire::agent_jobs` shares types
between the client and gateway; `agents::envelope` owns message formatting.

A caller supplies the JobId before admission. The same ID and request
fingerprint return the original job; changed content conflicts. Continue creates
a new JobId in the same exact conversation. At most one unresolved runtime job
holds its current-job slot. Origin and permission scope are immutable; an
explicit recipient change affects completion routing only. Missing historical
origin or provider scope stays unknown rather than becoming a root.

CLI message selectors equal to an agent's original job ID, including its unique
suffix, follow that agent's current job. Other job IDs remain exact. An explicit
RPC `MessageTarget::Job` always targets that invocation and refuses superseded
work. Retrying a retained delivery ID uses its frozen target and receipt.
Native conversation selectors retain exact provider and home validation.

The installed CLI uses one lifecycle projection for spawn, job inspection and
list rows. Detailed responses retain `job` and `agent` where provided by the
RPC, plus the existing `run_id`, `agent_id`, `previous_run_id` and
`provider_session_id` aliases. Top-level `jobId`, `agentId`, `latestJobId`,
`status`, `recipient`, `parent`, `result`, `resultText`, `delivery`, `attention`
and `detailsLoaded` describe that invocation. `status` uses the inventory's
`waiting`, `working`, `unknown`, `completed`, `failed` and `interrupted` values;
`job.execution.kind` retains the precise execution phase. A detailed nonterminal
result is `{kind: pending}`; terminal `result` preserves the stored evidence,
including unavailable and expired. `resultText` is nullable and preserves an
available empty string. `delivery` passes through the terminal completion's
delivery record, or null when no completion is required or prepared. `attention`
passes through the job's current attention record. Notice deliveries remain
under `job.notices`. Summary rows have `detailsLoaded: false`,
`result: {kind: notLoaded}` and null result text, delivery, attention and latest
job ID; those nulls make no claim about unloaded state. Admission without an
agent read also leaves `latestJobId` null. Raw RPC response shapes and durable
records are unchanged, so old apps and CLI copies keep working. Mixed-version
members apply the behavior of the gateway owning the target; old gateways can
still refuse agent-ID messages after Continue until upgraded.

Every agent subcommand accepts `--json`. `--host` accepts the local gateway's
exact member name or host ID as well as enrolled remote members. An unresolved
runtime job occupying a conversation's slot is conflict (exit 8), not refusal.
The exit contract remains 0 ok, 2 usage, 3 not found, 4 refused, 5 unavailable,
6 uncertain, 7 unsupported and 8 conflict. Retained failed message receipts keep
their existing failure semantics (exit 4); no failure class is backfilled.

## Durable lifecycle

The cluster upgrade is a one-way job-store change. After an agent gains a parent
tag or a job gains cluster state, gateways at `aa96ebb` and earlier reject the
new fields or enum variants. Recover by rolling forward to a fixed next patch;
never restore a pre-upgrade snapshot that would discard accepted jobs.

| Store | Older gateway behavior |
|---|---|
| `agent-jobs/v1/agents` | Rejects parent-tag fields and `remoteParent` origin. Never-tagged roots omit new fields and retain their old shape. |
| `agent-jobs/v1/jobs` | Rejects cluster admission, parent or attention fields, remote origin/recipient and `waitingForProvider`. Ordinary untagged jobs omit absent new fields and retain their old shape until they use a new state. |
| `agent-jobs/v1/messages` | Rejects a non-null `remoteRecipient` or remote sender/recipient. Local messages omit the absent field and retain their old shape. |
| `agent-jobs/v1/remote-intents` and `cancel-fences` | Ignores these new directories; cannot enforce their accepted work or Stop fences. |
| `identity/v1`, job-store `.epoch`, Claude receipt `.epoch` | Ignores these new files; existing receipt records keep their prior format. |
| `cluster/v1` members and credentials | Ignores this new store and cannot authenticate peer credentials. |

Ignoring a new store does not make a downgrade safe: the older gateway cannot
reconcile its accepted intents, remote deliveries or cancellation fences.

Admission, exact conversation binding and ancestry commit before useful provider
work starts. The initial input has a deterministic UUID derived from the JobId.
A job moves through admitted, bound, dispatching, running or recovering, and a
terminal outcome. Before binding, an unavailable provider is represented by
`waitingForProvider` with its provider name. The driver retries with its existing
250 ms to 60 s bounded backoff, retains the job until readiness or explicit Stop,
and never blocks another provider's admission or execution. No provider effects
have started in this state. Unknown is nonterminal. `JobSummary.active` describes an owned nonterminal runtime
lifecycle, independently of its observed state. `agent list --active` uses that
fact; imported historical uncertainty remains unknown and is excluded from the
active list. Native provider activity retains its separate inventory owner.
Connection loss, process signals,
idleness and time alone never mean completion and never free its slot.

Stop is persisted before the provider interrupt. It works after the client is
gone and is applied before restart recovery. A Stop that cannot be applied then
leaves only its own Codex turn unresumed, with the reason on that recovery task,
or its whole conversation while the job has no confirmed turn or belongs to
another provider; everything else recovers. A finished job's Stop is never sent to
its provider again. Stale controls cannot act on a newer job. A receipt
distinguishes accepting Stop from finishing the provider fence and cleanup. A completed turn is finalized from its exact history and
never dispatched again. A positively failed transient provider turn may schedule
up to five successor attempts in the same job and exact conversation. Each failed
binding and outcome, retry deadline and deterministic successor input identity is
durable before dispatch. Exponential delays include jitter; restart preserves the
budget and deadline. Before a due successor starts,
the gateway asks llm-router's `/health`. While llm-router itself does not answer
(its own degraded report counts as an answer), the job stays waiting without spending an attempt; afterwards one job per two seconds resumes on each
host, so an outage does not end in a rush. Stop during backoff prevents the successor. A successor asks
the agent to continue from history and inspect existing effects; it never replays
the original task. Unknown acceptance or outcome remains reconciliation work,
never permission to create another attempt.

Finalization atomically commits outcome, bounded result, Git snapshot and the
immutable completion envelope. Claude provider cleanup follows that commit and
has its own durable pending phase; a crash cannot erase the candidate before
saving the result or silently strand cleanup. Continue waits for provider cleanup.
Actual HEAD, branch and working-tree dirtiness are read independently of the
model's report; unreadable Git state stays unknown.

## Provider evidence

Codex dispatch uses the matched native accepted-input contract. Custody and
binding are durable before effects and acknowledgement. Same-ID retries retain
the original binding and reject changed payloads; they cannot bypass planned
suspension, Stop or the exact restart owner. The existing turn ledger retains
pending custody even before the user item appears. Canonical acceptance, turn
inspection and exact-turn items determine progress and the final answer.
Typed capacity, rate-limit, server and statusless transport errors, and HTTP
408/429/5xx failures qualify for retry. Authentication, quota, refusal, Stop and untyped errors do not.
Claude requires its failed result's authoritative `api_error_status` on a normal
or execution-error result, or its typed `connection_failed` API error when no
response arrived, which is saved as status 503 so an older gateway retries it
too; a known terminal reason must identify an API error. Its preceding
process must have reached the existing EOF/reap fence, and exact session history
must remain available. The matched Codex and Claude terminal protocols expose no
Retry-After header, so the job owner cannot observe provider-specific header delays.

A Claude chat turn without a job that ends in the same kind of failure, except a
429 usage or rate limit, is owned by `OutageResumes` (`gateway/outage.rs`). The turn's error says that the chat will
try to continue by itself. The owner saves the failed turn and, once the router
answers, sends one hidden notice whose delivery ID derives from that
turn, through the release pacing and retry budget jobs use. It sends only while
that turn is the chat's latest, no prompt followed it and no other client has the
chat open; anything else, an uncertain delivery, settling the chat or a Stop
naming the failed turn ends it.

Antigravity dispatch has no native accepted-input contract: ACP v1's
`session/prompt` carries no client id and cannot be reattached. The provider
saves the turn with the job's input id as its `client_id` before it sends the
prompt, so that saved turn is the acceptance ledger. Inspection finds the turn
by input id; a dispatching job without one was never sent and dispatches again,
and every other state comes from the saved turn's status. An interrupted turn
ends the job stopped with may-have-run effects and is never replayed. A finished
turn found before the job saved Running still settles with that exact turn. The
final Stop check and the turn reservation run under the job's execution read
grant, released before inference; local Stop and peer cancellation of an
Antigravity job take its write grant. Stop therefore either lands first and no
prompt is sent, or waits until the turn is saved and then interrupts it. `agent
items` reads an Antigravity job through its owner's `agent/jobs/items`, which
pages only the job's proven conversation in that owner's provider home. The
provider's refusals are typed: temporary pressure retries on the driver's
backoff, while a full store or conversation, a storage failure, invalid input
or an unavailable model finalizes the job failed before anything was sent. Antigravity jobs
schedule no provider retries.

A Claude start refused as invalid before the job owns a process, such as a
removed working directory, also finalizes the job failed with that reason.
Other failed starts stay unknown.

The native queue remains the sole Codex queue. Its replay uses the same stable
input identity, so a crash between native admission and queue-row removal does
not execute a second turn. The gateway reconciles queue attribution with native
positive receipts rather than inventing a queue ID for already-dispatched work.

A Claude job can span several turns. Its initial dispatch must be consumed and
an ordinary result must establish eligibility. Every top-level result, including
a task-notification result, replaces the candidate, except that a notification
never replaces the job's own prompt failure while that failure qualifies for
retry. Non-ambient background work
and pending recovery keep it open. Quiescence closes input, drains output and
reaps the process before the final result is frozen. A parent callback that
arrives during that drain is refused as busy and leaves the process alone;
delivery keeps it pending and retries, so it starts an ordinary turn once the
job has ended. A saved final candidate is
finalized after a crash; otherwise exact-session recovery supplies a generic
history-aware prompt. Code does not infer semantic completion from transcript
wording. Prepared recovery input keeps its UUID and payload across retry.

## Delivery

Completion uses `<JobId>:completion`; interim uncertainty notices have separate
IDs. A retry rereads the committed bytes. Neither an interim notice nor a manual
message can occupy the completion ID. Imported delivery IDs remain reserved even
when the old sender did not retain replayable payloads.

Execution and delivery are independent. Delivery can be pending, sending,
submitted, accepted, recorded, uncertain, blocked, unreachable, failed or
explicitly dismissed. Acceptance is not model consumption. An uncertain send
is reconciled against canonical provider evidence under the same ID; elapsed
time does not authorize a new send. Accepted/recorded obligations are settled.
A switched chat's `accepted`, `recovering` or `delivered` input receipt is
acceptance.
A blocked or unreachable parent does not discard the child's saved result.

Each unsettled obligation has its own in-memory retry schedule in `JobOwner`:
the next attempt is due `clamp(age/8, 1 s, 10 min)` after the last one, where
age counts from the notice or the terminal outcome, and an obligation without a
schedule, for example after a restart, is due at once. Wakes and dirty hints never
bypass it; a parent move, a native-route registration and a member's hello
expedite the affected jobs. An attempt from pending, unreachable or blocked first
records `sending`; reconciling sending, submitted or uncertain custody writes
nothing unless the state changes. Every persisted change journals
`agent_delivery {jobId, deliveryId, from, to}`.

A completion is handed to the user through the existing attention alert when an
attempt fails, the recipient is unknown or promoted, its receiver member was
removed, or it is older than 24 hours. Pending, unreachable and blocked states
past the window hand off without sending; custody states, and a failure stored
by an older version, hand off after one final reconciliation. Hand-off keeps
the last proven delivery state and settles the job: it leaves both drivers and
the admission reservations, and its payloads follow the normal 30-day retention
from the hand-off. Notices never raise attention. A terminal job's unsettled
notices are dismissed as superseded by the final result, and a notice that would
be handed off is dismissed instead.

Claude's parent receiver owns one intent/receipt ledger for both gateway and
native terminal routes. A terminal parent uses a holder started directly by its
async SessionStart hook. The holder proves its exact CLI process and inbox,
keeps the process-only token in memory and forwards prepared frames. It executes
no worker. Missing holder/socket/token becomes unreachable; it never triggers
terminal takeover. Registration after a gateway restart reestablishes that same
live route. Gateway-owned parents use their existing supervisor and Stop fence.

An older parent record can lack a route while retaining a gateway-owned turn
selection. Only that exact persisted selection plus a freshly available native
inventory proving no external client may restore its gateway route. A native
route is never converted, and restoration preserves Stop and its generation.

## Sender message receipts

`JobStore` also owns manual sender receipts under `agent-jobs/v1/messages/`.
Admission freezes the proven sender, exact requested target, raw-request hash,
envelope and envelope hash before target lookup. Lookup failure is a durable
failed receipt. Resolution freezes the exact conversation and target job before
effects; a later sender job or selector match cannot rewrite them. Per-ID claims
serialize only duplicate requests, and are acquired before the shutdown gate.

Running-job delivery holds a `JobStore` execution read grant from exact-current-job
validation through native custody admission. Execution transitions and successor
admission take that job's write grant, so an old delivery cannot cross into a
new invocation. Stop records and signals independently; it never waits for a model
turn. Only an Antigravity job's Stop takes the write grant, which orders it against
that job's input reservation. The owned message admission task
retains its per-ID claim and shutdown read guard after caller cancellation until
provider custody settles and its sender receipt is updated. Only admission is
fenced; queued turn execution remains owned by the native receiver.

The same delivery ID, sender, target and raw text reuse the retained receipt;
changed input conflicts. Sending is persisted before the native receiver acts.
Submitted, accepted and recorded receipts are never replayed. New Codex input
steers a positively identified running turn using its expected turn ID and stable
message ID; runtime targets must match their exact job binding. A refused or
uncertain steer never falls through to a queued successor. Native idle
conversations retain the existing native queue path. Explicit retries
reconcile unresolved native delivery using its original ID and envelope; a
superseded frozen target stays uncertain instead of receiving fresh input in a
newer invocation. There is no message scheduler or second provider registry.
`agent/messages/read` and `agent receipt ID --json` inspect the stored receipt.
A scoped client may read only receipts from its exact proven sender conversation.

A message to the latest completed or failed job admits one explicit successor
through the existing Continue owner, with a JobId derived from the delivery ID.
The expected previous job is checked again atomically at storage admission.
Accepted means that successor was admitted, not that the model consumed it.
Automatic message continuation cannot clear Stop; an explicit Continue remains
the deliberate restart operation. Parent callbacks retain their existing native
or gateway receiver and never take over a terminal parent.

Message records share the store's 512 MiB cap and process lease. Admission reserves
record and mutation space. Submitted, accepted and recorded receipts release
unresolved capacity immediately; submitted proves transport custody, not provider
acceptance or consumption. A failed lookup with no resolved target is also a
terminal receipt because no effect was attempted. These immutable receipts retain
their identity, hashes and delivery evidence while payloads expire after 30 days.
Blocked, unreachable, provider-side failures with a resolved target, and uncertain
receipts remain pinned for exact-ID reconciliation. Diagnostics are bounded, and
capacity refusal names the retained obligations that prevent admission. The
existing provider receiver owns reconciliation and Stop fences. Canonical native
selectors are `claude_UUID` for Claude and a bare UUID for Codex; `codex:UUID`
also selects Codex. A raw Claude session UUID never substitutes for its canonical
thread ID. Cross-host operations use the exact owning member and its pinned
cluster link; lookup failures never guess a host or fall back to an SSH send.

## Detached command waits

In a top-level gateway chat, `agent wait -- just test` returns a wait ID and
log path immediately. End the turn to resume on completion. Inspect this
chat with `agent waits`. Stop or `agent waits --cancel ID` suppresses a pending
wake. Neither kills the detached command nor retracts a submitted input.
A delegated job must keep its turn open. A read-only turn cannot arm a wake.

The CLI detaches a runner in its own session. While its caller is live the
local coordination socket proves the runner's ancestry. JobStore binds its
PID and birth, the host incarnation, native owner and public chat before
launch. The runner inherits the tool environment and directory, closes tool
streams and publishes one create-only result. The gateway never runs commands
or persists their arguments. Retaining a general caller handle would extend
its authority and leave completions during downtime unreported.

JobOwner checks on startup and every two seconds while armed. It checks
runner identity before reading the bounded result. A missing runner without a
result wakes the caller with an unknown outcome so it can check the original work.
The gateway alone freezes a message
and submits it with a reserved `wait:` ID through the conversation input ledger.
The ledger resolves the current member and reconciles ambiguous custody on
the same input. Only proven retryable non-starts can take a new attempt.
Accepted means the provider took custody. It does not prove a model read it.
Transient conflicts and proven turn-end races retry with backoff. Ownership
changes, refusals and unconfirmed delivery at the 24-hour deadline surface
through agent result attention.

Each host retains at most 256 records with 64 outstanding at once. Logs keep
the first and last 512 KiB of combined output inside the job store budget.
Settled directories expire after 48 hours once the runner is gone, or oldest
first under pressure. Older gateways
ignore waits. Resolve pending waits before rolling back or upgrade again
before their deadline. Never relaunch work based on missing notification alone.

## Caller authority and read-only work

Caller capture checks kernel PID/birth ancestry against actual provider-owned
tool processes. One lazy walker stops at the first proven Codex tool root or
Claude session owner after checking its live birth identity and every intervening
parent link. Unrelated launcher
ancestors above that owner may be unreadable and carry no additional authority.
Without a proven owner, the complete walk retains its existing fail-closed
behavior. An unreadable caller, intervening process or owner retains its exact
error. This fixes the SSH-launched Claude caller failure present in 3.74.0 and
`aa96ebb`: their eager walk could reach a privileged SSH launcher before checking
the valid Claude owner. It never trusts `AGENT_ID`, provider environment IDs or tmux's
global environment. Capture briefly rechecks an unpublished process entry,
without changing the requested identity. The captured handle is conversation-scoped, unguessable, bounded to 1,024
in-memory entries and lost on gateway restart. Detached work passes it explicitly;
its capturing tool process and turn may end. Codex capture freezes the exact
conversation in this gateway's fixed provider home; tool-process re-proof is not
conversation ownership. Claude use checks the exact runtime or native inbox owner
against the captured PID/birth and conversation, refusing a changed owner. Deliberate standalone work selects
operator intent explicitly.

The JobOwner owns one Unix coordination listener for the gateway lifetime,
namespaced by its actual store root. It verifies the kernel peer and current
provider process, then resolves the conversation's current job from the Agent
record. Jobs and native continuations share that endpoint; finishing a job does
not remove a conversation's tool route. Self reads, parent messaging, title
changes and reads of the caller's own message receipts require a registered job.
Caller capture and top-level command waits use independent caller proof.

Older provider environments retain a per-job socket path. Only ENOENT for the
recognized old path can try the canonical local scoped listener, carrying the
old socket explicitly. Before any action, that listener proves the old path
belongs to a retained job in its own store and to the actual caller's exact
conversation. This prevents an isolated instance from falling into the default
host. Existing, refused and denied routes never try another endpoint. No scoped
failure falls back to the operator bearer. Remove this narrow migration once
retained provider environments no longer name per-job sockets. Full-access clients use the existing
credential owner for other operations. This preserves the current same-user
trust boundary, not a hostile same-UID security sandbox.

Codex moving family aliases such as `codex-sol` and `codex-luna` select the
newest numeric native catalog version in that family. An exact visible
(non-hidden) native model such as `gpt-6.1-sol` keeps that version; a hidden
retiring model or an unavailable older family ID such as `gpt-5-sol` retains the
newest-family fallback. Exact external catalog IDs such as `<provider>/<model>`
keep their configured provider and verified harness
capability, supported effort and no-service-tier contract. A bare ID naming both
an external entry and an available native family is refused as ambiguous;
use the native family alias or a distinct external catalog ID.

Before a fresh native OpenAI Codex start (resolved `ExecutionSettings::Codex`
with `modelProvider: "openai"`), `spawn_agent` reads Codex usage from the local
gateway, also for `--host` starts. With llm-router Codex accounts, that is the
account directory (`GET /claude/accounts`): the router picks the login for each
conversation, so the check averages each general allowance window over every
account whose credential is ready, treating the accounts as equally large. A
window that some account does not report is not counted. Without router Codex
accounts it is the host's own login (`account/rateLimits/read`). When a general
allowance window has 10% or
less left, it admits nothing and exits 4 (`kind: lowUsage`); the message asks
the calling agent to let the user choose between Codex anyway and a model
outside the OpenAI Codex subscription, such as Claude or an explicit external
model. External Codex-harness selections (`modelProvider` other than `"openai"`)
neither read nor gate on that subscription allowance. `--despite-low-usage`
carries the user's override and skips the check. Unreadable usage skips the
check with a stderr note.
Continuations are never checked.

The guard uses the resolved catalog provider, not a prediction of llm-router's
later inference route. A native OpenAI selection remains checked even if the
router is configured for an external provider or may divert it there after
subscription exhaustion. Route selection, external model/request eligibility
and the decision to avoid ChatGPT credits belong to llm-router; native rate-limit
reads do not prove that a particular request will be served externally.

Local and remote starts share caller proof and scope inheritance. `spawn_agent`
has no read-only preset: an unrestricted caller's launch uses full scope, and
read-only scope remains only on retained conversations launched before its
removal and on the children they start. An unrestricted
native caller uses the existing full-access coordination contract; a managed
read-only caller's child retains that root and cannot widen its scope on a hop.
The receiver validates target paths inside that root. Parent tags grant no scope.

Codex read-only uses its native sandbox, core-only tool environment and disabled
inherited MCP/hooks/apps/plugins. Claude read-only preserves the limited tool
set and Bash policy but is honestly tool-limited, not an enforced sandbox.
Continue cannot escalate a conversation's scope or switch its provider home.

## Bounds and shutdown

The store owns an exclusive process lease and fsynced atomic files. Its 512 MiB
budget counts retained and temporary data; admission reserves future job,
result and provider-evidence space. Prompt, encoded result, job and provider
evidence bounds are 512 KiB, 256 KiB, 1 MiB and 1 MiB respectively. Up to 256
unsettled runtime jobs are admitted only while reservations fit. Settled payloads
can expire after 30 days or under pressure, preserving identities and hashes.
Unknown work and unresolved deliveries are not silently evicted.

The driver uses coalesced provider-change hints and bounded reconciliation.
Healthy running work is not polled for completion; retryable failures use
bounded backoff and unsettled delivery its per-obligation schedule. Existing gateway admission and shutdown
own the drain. In-flight job operations quiesce before provider suspension;
`prepare-shutdown` must fail when its preservation contract cannot be met.
Normal restart recovery and ordinary progress use the same job owner. While a
Codex turn's activity is not yet observable, such as pending restart recovery
or an unbootstrapped inventory, reads report the job unknown and the driver
retries without an interim notice.

## Historical cutover

Private operations freeze old admission, drain existing writers and callbacks,
then convert immutable copied evidence once. The candidate gateway reads the
staged canonical records before activation. Unknown outcomes, timestamps,
ancestry and delivery certainty remain unknown. Imported ancestry uncertainty
names its exact provider thread; doubt without a thread is evidence about no
conversation, so the job store refuses to open while such a record is present,
failing every job, message and ancestry lookup on that host. No runtime legacy
reader, second registry or import RPC remains. Provider history and rollback
snapshots are retained data, not an alternative execution path.

Explicit Continue can start a new job after an imported Claude record whose old
outcome remains unknown. Admission requires the recorded exact conversation and
provider home, retained permission scope, authoritative native model and working
directory, completed provider recovery, no gateway active turn and a successful
external-client inventory showing no other owner. Missing evidence refuses
admission. The old job and immutable ancestry remain unchanged. Historical
settings are resolved for the new invocation from native history; standard mode
is the new invocation default unless explicitly overridden, rather than an
assertion about the old run's speed setting.

## Claude continuation settings and rollback

A continuation with no explicit settings keeps the conversation's recorded
model, effort and Fast selection at dispatch, including on retries after a busy
turn. Claude reads it under the conversation lifecycle lock. The old job spec
supplies a fallback for conversations without a recorded selection. Once a job
has run, recovery also uses the conversation selection.

The store persists the implicit-selection intent as `inheritClaudeSelection`
on those job records. Older gateways reject a store with that field. Keep a
matching reader or roll forward after accepting such a continuation. The job
RPC wire shape stays compatible.

## Retry-state rollout and rollback

A nonempty `providerRetries` record and the `retryWaiting` execution state require
a gateway that understands this format. Once retries have written these records,
keep a matching gateway reader during rollback; older gateways reject them.
Never restore an older store snapshot over jobs admitted or changed afterwards.

## Antigravity rollout and rollback

Gemini jobs run `agy acp` in the job's recorded working directory using
the host's normal Antigravity profile and the gateway's per-turn MCP access.
Continue reopens the same native session. Antigravity jobs require full tool
scope. Read-only jobs need a provider that enforces that scope. A job chooses
its inference route like the user's own Gemini chat: without `--route` it
follows the host default, Automatic unless changed in Accounts & Usage, so an
exhausted Google AI Pro quota moves it to the router's Auto chain. `--route
<id>`, including `auto`, sets the job conversation's route when its thread
opens, like choosing that route in the chat; later turns, continuation and
recovery follow the conversation's route.

A job record with `antigravity` settings or an `agent-antigravity-` id requires
a gateway that knows the provider; an older gateway refuses to open that store.
A remote Antigravity job writes its spec into the originating host's store too,
so both hosts become one-way at the first such job. Only an upgraded launcher
can name the provider, and it forwards an Antigravity start or Continue, judged by
the job's own provider, only to a peer whose `cluster/hello` advertises `agent.jobs.antigravity.v1`,
refusing it as `unsupported` otherwise. Roll forward once a host has stored an
Antigravity job. As with retries, never restore an older store snapshot over
later jobs.

## Host identity

Authorized `/health` includes top-level `hostId` and `incarnation`, each a UUID.
The host UUID persists at `identity/v1` across restarts, address changes and key
rotation. The incarnation fences the job store and delivery receipts. Each store
has a random `.epoch` created once: `agent-jobs/v1/.epoch` and the configured
Claude home's `remotecoder-history/.epoch`. Startup rotates the incarnation when
an epoch is missing or differs from the retained identity record. An inconsistent
job store also invalidates it before startup fails. Remote input must match the
recipient's current incarnation before native delivery custody can have effects.

Restoring bytes in place within the same epoch is not automatically detectable.
After restoring backups, run `cluster reset-identity` before rejoining members.
A full disk clone requires that same reset. Existing membership is removed before
a new identity joins. Identity and epoch files use `storage/private_state` and
never derive identity from a hostname, address or authentication key.

## Cluster v1 contract

`wire::cluster` owns the versioned member, intent, cancel-fence, caller-authority
and protocol records. Remote provenance is `Origin::RemoteParent`; each Agent
has a separate nullable `parent` tag `{hostId, threadId}`. A per-job remote
recipient carries `hostId`, `incarnation` and the exact provider conversation.
Membership credentials prove `Grant::Peer {host, membership, digest}`; request
fields cannot choose that principal. Membership removal retains its tombstone.

Other modules use `Gateway::cluster_link().await` to obtain an `Arc<Link>`.
`Link::members().await` returns public `MemberView` rows; `host` is the UUID
(serialized as `hostId`), and `name` is its alias. `Link::call(host, method,
params).await` uses one pooled, pinned TLS connection per membership. A
`LinkError` retains failure provenance, `class` and `transmitted`; only `transmitted == false`
proves that the requested method was never handed to the socket owner. Each
connection owns a continuous reader and a capacity-one request channel; close,
EOF or an error evicts its cached socket and resolves pending receipts. Kernel
TCP keepalive uses a 10-second idle, 5-second interval and three probes to end
silent dead connections. A transport
failure reconnects once within the same eight-second deadline if nothing could
have been transmitted, or if the RPC metadata classifies the method as a query
or status read. A possibly transmitted mutation is never replayed by Link.
`Gateway::host_identity().await`
returns `HostIdentity {host_id, incarnation}`.

`cluster/list` returns `self {hostId,name,incarnation,version,protocol}` and
`members [{hostId,name,membership,state,reachability,version,protocol,load,routes}]`.
Reachability has `state`, `since` and nullable `lastSeenAt`, with RFC 3339 times.
A member is `unknown` until its first hello succeeds or fails. Member connects
race a route's resolved addresses with staggered starts, and every change to a
failure state is logged with its reason.
Listing probes active members concurrently within Link's single eight-second
deadline and preserves the last successful `lastSeenAt`. A cold connection reuses
its handshake hello. Socket termination wakes only that member; routing socket
noise does not wake delivery. Incoming hellos and changed reachability signal only
`Link::wake_member`; the member worker expedites that member's pending deliveries
before its next pass. Peer application errors retain
the connection and do not change reachability. No periodic hello polling runs.
Removed tombstones stay private. Load, when available, is
`{cpuPercent,memoryPressure,activeAgents}`. Every job read/list and conversation
agent row adds `ownerHostId`, `parent` and `recipient`. Parent references always
use `{hostId,threadId}`. A cross-host conversation-agent query uses
`{parent:{hostId,threadId}}`; omitted `hostId` means this host. The parent's own
host adds `kind:"remote_intent"` stub rows with `jobId`, `ownerHostId`,
`intentState`, `parent`, `lastActiveAt` in epoch seconds and string `title`. An owner's real row
replaces its stub by `(ownerHostId,jobId)`.

Cluster-wide CLI reads include `coverage [{hostId,state,since?}]`,
where state is `ok`, `unreachable`, `unsupported` or `refused`. `agent list
--host MEMBER` narrows the cluster list to that member.
`agent/parent/set {agent:{hostId,threadId},parent:{hostId,threadId}|null}` goes to
the agent's owner and returns the updated row. A cycle is `usage`; an unreachable
parent-chain hop is `unavailable`. Provenance and authority never change with the
tag. The caller starting a new turn receives its result; moving a tag transfers
unaccepted results to its new parent or to the user when promoted.

An adopted native conversation has no inferred execution policy. Moving a running
native turn under a parent creates a runtime Job with unknown specification and
its exact native input/turn binding when proved. A parent-initiated message to an
idle adopted conversation first commits a successor Job and freezes it in the
message receipt, then uses the existing native input owner with the Job's stable
input ID. Steering an obligated turn keeps that Job. App-initiated later turns
create no callback by default. Historical imported records remain inert.

Unknown-spec runtime Jobs only observe and finalize exact native evidence. They
never dispatch, retry, launch or recover execution, infer settings from a header,
or acknowledge managed-Claude job evidence. Explicit Job Stop is unsupported
(exit 7); stop the exact native conversation through its owning client. Proven
terminal outcomes use the existing bounded result reader, finalizer, completion
envelope, recipient and retention. Native completion follow-ups use
`message_agent`, keeping new input with its native policy owner instead of
attempting a specification-based Continue. Missing input or terminal evidence stays
unknown, with an interim notice describing the gap and native Stop route. Delivery
of that notice satisfies its delivery obligation without settling execution.
After notice acceptance, an unresolved observation requests no timer retries;
existing provider events and shared reconciliation passes drive later reads.

These Jobs add no persisted fields or enum variants. Old apps and CLI copies can
read them. Each member applies the behavior of its installed gateway. An older
gateway sharing the store can read an unknown-spec runtime Job but cannot
reconcile it; it fails closed until upgraded. Roll forward instead of downgrading
with unresolved observations. Adopting an idle conversation adds no Job until
its parent sends input.

A move changes the parent tag immediately. Positively unaccepted completion
obligations follow the current tag. An uncertain send retains its frozen old
receiver and delivery identity until reconciliation proves non-acceptance; it
then follows the current tag. If that reconciliation cannot finish because the
old member was removed or its 24-hour receiver window expires, the delivery
keeps its last proven state and is handed to the user with its saved result. It is never
readdressed to another parent or silently discarded. A promoted result remains
available to the user. Unknown native acceptance never authorizes another turn.

The authorized health response includes top-level `hostId` and `incarnation`
UUID strings. Operator key rotation changes neither. Cluster protocol 1 uses
`cluster/issue`, `cluster/accept` and `cluster/remove` with a membership UUID;
only a local operator can mutate membership. Each side stores its issued digest,
the other side's credential, direct `wss` routes and SPKI pin. Issue is idempotent
per membership. Removal revokes existing sockets, retains a tombstone, stops work
admitted by that membership and retains results. An unreachable half stays
`remove_pending`. Joining again requires a new membership UUID.

`agent/jobs/admit` returns the normal admission receipt plus `protocol`,
`ownerHostId`, `jobId`, `address`, typed `state` and `incarnation`. `address` is
null until a provider binds the exact conversation. The stable admission key is
`(ownerHostId, jobId)`. The parent's host saves a bounded RemoteIntent before
sending admission bytes. Uncertain admissions retry the same identity and
fingerprint. A definitive refusal closes the intent; a changed incarnation
makes it unknown. Stop is durable before transport, and a CancelFence on the
receiver prevents a delayed admission from starting native work. A confirmed
Stop closes transport retries without removing its retained receipt.

The execution driver owns provider custody and local delivery. The cluster
driver owns member network work, with independent member backoff, at most 64
members doing network work concurrently and at most 64 delivery operations per
member. Each member link serializes its socket. A slow member cannot block local
launches or another member. Both drivers belong to the gateway lifecycle and resume durable
records after a planned restart. There is no separate remote outbox.
Accepting membership wakes the driver, whose new member worker sends hello and
retries an unavailable member with its bounded backoff.

`list_agents` defaults to the cluster; `--local` narrows it. Every fan-out result
includes per-host `coverage`, and `--cursor` resumes each host independently.
Bare IDs resolve locally first and then uniquely across members. Native session
inventory comes from the sessions projection; unavailable inventory remains an
error. Catalog schema 2 rebuilds provisional catalogs with UUID-scoped session
keys. Incoming peer searches stay local; cluster coverage retains each link's
unreachable, unsupported or refused state. Unknown native activity is excluded
from `--active`. Native conversations
can be inspected, messaged, stopped, adopted, moved or promoted. Continue refuses
with `unsupported` when native permission evidence is unavailable; it does not
invent a JobSpec from a thread header.

Claude child sidecars (`claude:<parent UUID>:<child ID>`) are listed and read
through sessions. They have no resumable provider thread, so lifecycle operations
return unsupported (exit 7). Unrecognized conversation IDs never route to Codex.

Every agent row includes `ownerHostId`, the current nullable `parent` address
and its turn's `recipient`. Native ancestry stays immutable provenance. Thread
headers with a current tag or native parent expose `parent: {hostId, threadId} | null`; untagged native roots preserve their provider response bytes. Relation JSON exposes
`parentHostID` and `parentThreadId`. Promotion classifies the conversation as a
root. Parent changes invalidate ancestry and agent-view caches. Remote-intent
stub rows use `lastActiveAt` in epoch seconds, matching real rows, and every
conversation-agent page carries a revision derived from its final rows.

`cluster add SSH_HOST` enrolls every pair over SSH through each host's installed gateway,
skips active pairs and reports per-pair JSON. Partial enrollment exits 5;
rerunning finishes existing membership IDs. Peer credentials cannot issue or
accept another membership. `cluster list --json` reports reachability, version,
protocol and measured CPU percentage, typed memory pressure and active agents.

A failed first `hello` lookup returns unavailable (exit 5) before an immutable
admission or intent exists; nothing is queued for later transmission. Abandoned
applies after a complete immutable admission exists but cannot be sent. Admission
uses one typed operation, `start(JobSpec)` or `continue(ContinueParams)`, through
`agent/jobs/admit`; its fingerprint includes the operation kind and full payload.
Reusing a job ID with different admission inputs is conflict (exit 8), including
changing Start into Continue.

## Indexed lifecycle work

JobStore owns the derived conversation, parent, current-head, active-agent,
ordered-page, reversed job-ID suffix and per-member pending-work indexes. Every persisted agent, job or
intent transition publishes its index change in the same store critical section;
startup rebuilds the indexes from retained records. Parent moves and promotions
update the parent index and wake only members with affected pending deliveries.
Ambiguous continuation branches retain an unresolved head. Ordinary head reads do
not walk the continuation history. Active inventory pages use an ordered index of
nonterminal runtime jobs and never query native session inventory. Their cursors
advance only over active jobs, including provider waits, retry waits and unknown
runtime outcomes; historical imports are excluded. Job suffix resolution uses an
ordered reversed-ID range and returns at most two matches, keeping ambiguity
explicit.

Network workers subscribe to their member's coalesced watch and read only that
member's pending jobs and intents. Delivery attempts that change only the retry
receipt do not wake themselves and bypass backoff. Each watch retains one revision;
record sets are derived from the retained store. New work has a 512 MiB storage
admission budget; runtime reservations and unconfirmed remote intents each cap at
256. Settled payloads expire after 30 days, but job records, receipt metadata and
their indexes have no count-based retention or eviction policy. Their size grows
with retained history even after payload expiry; record retention is separate
follow-up work.

Members owns one parsed immutable snapshot. Authentication and selector reads use
its indexes without disk reads. Its atomic file transaction serializes mutations;
a successful write swaps the snapshot and wakes membership observers. External
membership-file edits are unsupported while the gateway is running.

The existing JobStore persistence mutex still spans accounting and disk I/O.
The per-member Link socket mutex still spans one request/response exchange, with
an eight-second deadline, including slot admission, so one slow request can delay other requests to that peer.
These ordering boundaries remain explicit follow-up work; other peers proceed
independently. Native session inventory freshness and ingestion remain owned by
sessions, including its pending event-driven single-writer repair.

### Admission custody and parent graphs

Remote admission has one JobStore-owned claim per intent. The retained intent is
checked after acquiring that claim, and transmission uncertainty is persisted
before sending. A later connection failure cannot erase an earlier uncertain
transmission. Abandoned intents are never sent. Delivery transport failures also
preserve uncertain custody; only positive receiver evidence of non-acceptance
allows the current parent tag to retarget a result.

The owning job store validates the current local parent graph and commits a move
under the same lock. Remote observations are gathered before that critical
section. Simultaneous moves across different hosts can still create a cycle;
there is no distributed graph lock. Parent mutation and descendant walks stop at
16 levels. Root classification uses at most 32 cached links and treats a detected
cycle as a root. CLI lifecycle operations do not walk parent chains locally.

A read-only child can send free-form MessageParent input to its immutable proven
origin parent without arbitrary steering permission. Moving it under a new parent
still routes completion there, but free-form MessageParent to that new parent
requires ordinary steering authorization. A placement tag grants no authority.

Child and descendant pages merge only the selected agents' ordered job ranges.
For K selected agents and R returned rows, selection costs O(K log J +
(K + R) log K), with at most 16 descendant levels. An empty parent costs O(1).
Recent and active pages retain ordered seeks. Unsettled-intent admission uses an
O(1) counter; cancellation fences use an exact O(log F) key lookup. These costs
exclude inherited storage accounting, reclaim sorting and persistence under the
store lock, which remain separate follow-up work. Retained records and their
indexes still grow with J; this change adds no retention policy.

Membership tombstones are terminal. Repeating removal succeeds without changing
a removed record back to pending. Revoked credentials gain no Grant: an exact
retained tombstone can return only a typed membership_removed refusal. A pinned
peer matches its host and membership before treating that refusal as positive
removal acknowledgement. Other credential failures never complete removal.

## Transcript attribution

The gateway adds optional `rcInput` to single-text userMessage items.
It projects the native item before remapping a switched chat, recording replay or
publishing to clients. Reads use the same projector. It removes provider claims
and keeps the original text. Unrecognized or missing presentation falls back to
the original message. Older clients may show raw text until updated.

- `{kind:"agent",agent}` is verified. Only these rows have a sender and
  stay out of human editing, recall and change anchors.
- `{kind:"automation",runs}` presents the name, runId, summary, task and event
  of each run in provider order inside one item. The optional producer summary
  is display data. Without one use the event type and time, then the task.
  Merged documents must cover the whole input and match the provider send count.
- `{kind:"xml",root,preview,fields}` presents a complete XML document as literal
  labeled values. Both document forms retain ordinary prompt actions and
  establish no sender, outcome, permissions or routing. Voice, questions,
  composer markers, attachments and mixed prose keep their existing handling.
  Document parsing excludes DTDs and is bounded to 128 KiB, 2,048 nodes,
  32 levels, 24 displayed fields or 32 runs. When a history page exceeds its
  response budget, remove document presentations before verified agent rows.

The agent payload uses the following evidence. The client ID and SHA-256 of the full
input must match JobStore evidence. Two different proofs for one client ID prove
nothing. The receiving thread is not part of the match, so a fork keeps the sender
of every message it inherits. Plain prompts use the admission caller.
Message receipts and job obligations supply immutable envelope hashes, including
after payload cleanup. The sender is the bound conversation, never a title,
mutable parent, or a claim in XML. Claude deliveries use their native UUID.
Merged texts require matching senders, forms, order, digests and known boundaries.

Peers advertising `agent.inputOrigin.v1` receive the source thread and form,
with host supplied by the authenticated link. Remote deliveries and explicit
resumes keep compact input bindings under the existing store cap. Bindings
contain no body, grant no permissions and do not establish delivery. A missing
binding, ambiguous sender, attachment, unknown envelope or insufficient space
leaves ordinary client behavior intact. Existing peers retain their protocol.

Every verified agent variant carries sender {hostId, threadId}. Messages and notices have body.
Completions carry outcome (completed, failed with reason, stopped with effects)
and result (available with text and truncated, unavailable with reason or expired).
Use the installed agent command's help for current invocation and retry rules.
