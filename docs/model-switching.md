# Model switching protocol

The gateway advertises `capabilities.conversationSwitching: true` in `daemon/ready` params. Resolution is a read, also usable by authenticated headless callers. Keep the existing paths with older hosts for ordinary chats. Fail closed if a switched chat cannot be operated safely. All identifiers below are opaque strings scoped by the connected host. Revisions and sequences are nonnegative integers. Optional fields may be absent or null.

## Identity and handoff

The public key is the execution host and original thread ID. Resolve a native member ID to that key before accepting new work. A question, Stop, inspection or steer belongs to its original execution, even after another save. Alias lookup does not confer authority. Use the header’s actions for operations that require history from one native member. A disabled action must not run against only the original member.

Create another member only when the first incompatible input is claimed. A new Codex member starts on its existing control connection before a rollout exists. A newly minted Claude member has a saved selection before its first transcript exists. Only resume a member after confirmed acceptance. The gateway applies the chosen inference route after admission. The router’s returned mapping must confirm an override change before dispatch. The provider owns Antigravity route persistence.

Keep each member’s native history intact. On the next real input, give the new model the conversation it missed: every message, tool call and result in order, without private reasoning. Tell it plainly that the user switched the chat to it, who wrote each part, what is left out and how to read that with `agent items`. Never disguise another model’s work as its own.

One selection decides what fits, and each harness receives it in the strongest form it accepts:

| Destination | Form | Limit |
| --- | --- | --- |
| Codex | Native Responses items through `thread/inject_items`, between two developer markers. The closing marker carries the takeover note. | 450 KB |
| Claude | A quoted conversation in the note block after the user’s own words. | 450 KB |
| Antigravity | The whole chat quoted in the session context, sent with every turn and stored by the gateway. Turns the session already holds appear as one-line markers. The note goes with the message. | 300 KB |

A smaller known context window lowers the limit. Messages come first. The newest 100 KB of tool calls stay in full up to 32 KB a side, and older ones keep the start and end of each side. When that still doesn’t fit, the oldest tool calls go before any message does. A Claude compaction summary stands in for older tool calls. Visuals carry the text they showed, once per title. Images carry the path of a stored copy.

Coverage is `complete` when every message was carried, even if tool results were shortened. A left-out message or an unreadable source makes it `partial`. When nothing could be read it is `unavailable`, and the note says so. Cache reuse within a provider depends on that provider.

## Resolve and save

`conversation/resolve` accepts `{threadId}` (public ID or verified native alias) and returns the header directly. An unknown or ambiguous ID fails. With an optional `turnId` the result also carries `turnSelection`, the model and settings that wrote that turn, when they are known. Also expose the header as `thread.rcConversation` on switched rows and reads. Send `conversation/changed` with that header as params on each committed change. Ignore stale revisions.

```json
{
  "threadId": "public-id",
  "cwd": "/workspace",
  "revision": 3,
  "selection": {"provider":"codex","model":"catalog-id","effort":"high","route":null,"serviceTier":null,"summary":null},
  "observationMode": "gateway",
  "switched": true,
  "actions": ["switch","start","steer","interrupt"],
  "active": {"turnId":"original-turn","provider":"claude","model":"previous-model","effort":"medium"}
}
```

Provider is the harness (`codex`, `claude`, `antigravity`). Use the host model catalog including external model IDs. The model ID alone decides which provider serves an external model, so look that provider up in the catalog. The last four selection fields are nullable. `route` is the inference provider the user pinned for the chat, never the model's provider. Active is optional. Its model and effort are nullable. Use the running turn’s frozen choice when available. Mode is `gateway` or `native`. The client recognizes switch, start, steer, interrupt, queue, fork, compact, voice, rename, changes and route. The route action means the switched chat's model can use a pinned inference provider. The switch action authorizes showing the picker, subject to target validation. Optional `switchDisabledReason` explains unavailable switching. Preserve the active execution independently. The first accepted turn after a change carries `turn.rcSwitch` with `{provider,model,revision,coverage}` in live and historical data. Coverage is `native`, `complete`, `partial` or `unavailable`.

`conversation/settings/update` takes `{threadId,requestId,expectedRevision,selection}` and returns `{status:"saved"|"conflict",conversation:Header}`. Reuse the same request ID for transport retries. Validate the complete choice before commit. The first change to the effective selection sets `switched` immediately, including a change within one harness. It remains set when returning to the original model. It selects the gateway admission and observation paths. Only incompatible changes require a new native member. A replay after a later save returns conflict with the current header. Saving starts no turn and changes neither an active route nor a rule. Do not silently downgrade an incompatible choice.

Leave `selection.route` out when saving. The gateway then keeps the chat's pinned inference provider while the chosen model stays in the same harness and its harness's default provider serves it, and drops the pin otherwise. The first change copies the pin from its native owner, and a save fails if that owner cannot be read. An explicit null clears the pin, because older clients send it. `conversation/settings/update` with only `{threadId,route}` changes or clears the pin of a switched chat from its next message, without a new revision. `GET /conversation/provider` reports the saved pin for every switched chat.

Use native preferences until a real change. An unchanged pick retains its revision and replay identity without copying settings. Serializing older settings writes with saves lets them invalidate stale revisions. Gateway admission stays in force after a real change because an older start cannot enforce a revision or a saved inference route. Only chats with secondary members count toward the 8,192 mixed-chat limit. An empty or unreadable working directory must be resolved from native state before a new claim or save. If it cannot be resolved, return `conversationUnresolved` and leave the input unclaimed.

## Fork

`thread/fork` on a switched chat takes the same `{threadId,lastTurnId?,lastItemId?}` as any fork, cuts at any turn or completed assistant message of any harness and returns a new switched chat. The gateway copies every member through its last turn at or before that point, inside each harness: Codex through its own `thread/fork`, Claude through a transcript copy, Gemini through a native session fork at the latest turn and a history copy elsewhere. A member without a turn by then is left out. The timeline rows and switch markers up to the point come along. Inputs, queued work and text carried into a Gemini session do not.

The copy of the original member names the new chat, or the first copy when the original had no turn by then. A fork from the latest reply keeps the chat's saved choice except its pinned inference provider. A fork from an older reply continues with the model that wrote it, also when a later choice was saved. A message before the end of the latest reply counts as older. The next input hands over only what its target missed, and a Gemini history copy starts a new session with the whole chat. That input also tells each model once that the chat is a fork, by the wording ordinary forks use.

The copies become a chat in one transaction after all of them exist. When one fails, the gateway deletes the Codex and Gemini copies already made and reports the failure. A Claude copy is made last, right before the transaction, and is the only kind that cannot be deleted: if that transaction fails or the gateway stops just before it, the copy stays and lists as an ordinary Claude chat.

## Submit and reconcile

`conversation/input/submit` takes `{threadId,inputId,input,ifActive,expectedRevision?,expectedTurnId?,constraints?,automation?}`. Input is the ordered turn/start input array, including existing attachment fields. Interactive submissions carry expectedRevision. Pass through supported turn/start fields additionalContext, cyberAccessProgram and collaborationMode. Unsupported fields fail explicitly. Explicit steering requires expectedTurnId and cannot become a start. ifActive is queue, skip or steer. For interactive queue controls keep thread/queue methods with the stable public ID. A wait response never owns a queue entry.

Claude can accept new input on the same runtime while only background tasks remain. A reserved start, an untaken input or an ordering hold still blocks a new start. So does a Claude session that still reports itself working: a message or background result that arrives as a reply ends gets its own turn first, and the next model receives both. Announcing a message at the start of a turn does not count as taking it. Background work blocks handoff to another member (`wait` with `backgroundWork`) and keeps its process and route in use.

For a steer, `skipped` or `notStarted` with `turnNotRunning`, and `conflict` with `turnChanged`, mean the named reply could no longer take it. Return that submission to its original draft with its attachments, preserving newer work. Never start or queue a replacement. An unknown outcome never authorizes this recovery.

A bound scheduler submits a run ID as inputId. It includes the event and prompt in its existing ordered text input, plus `automation:{id,runId}` and `constraints:{access,cwd?,account?}`. Access is full-access or read-only. Account constrains Claude execution. A rule on an existing chat runs with the chat’s saved choice and never names a model. Server authentication owns attribution. These fields cannot confer permissions. Incompatible targets are blocked. A worker cannot grant itself an automation identity.

`conversation/input/read` takes `{threadId,inputId}`. Both calls return `{threadId,inputId,disposition,attempt?,revision?,turnId?,provider?,mode?,reason?,message?,retryable?}`. Attempt is an integer. Mode is start or steer. Use public threadId and native turnId. Match duplicate inputs before checking revisions. Changed payload under the same ID conflicts.

| Disposition | Caller behavior |
| --- | --- |
| wait | Unclaimed, retain with sender. Retry identical request when eligible. |
| claimed, sending | The gateway owns the work across disconnects. Poll by input ID. A turn ID on a steer claim identifies the intended recipient. Wait for delivered. |
| unknown | Reconcile by input ID. Hold ordering unless the gateway explicitly reports `reason: "inactiveUnknown"`. That releases ordering while the outcome stays uncertain. Never re-send this action on that evidence. |
| accepted, recovering | Require turnId for a start, inspect exact turn through turn/inspect and existing output pages. |
| delivered | Steering receipt with turnId. No shared turn completion implied. If Claude's process ends before it takes the message and its transcript lacks it, the receipt becomes `unknown` with `inactiveUnknown`. |
| skipped, blocked, conflict | Final decision with reason. Refresh on conflict. |
| notStarted | Only after proven non-start. A new attempt requires its previous attempt number in retryAttempt. Automatic retries also require a retryable receipt. An explicit Start now on a queued message may retry any proven non-start. A retry without a stored receipt returns missing and cannot launch. The scheduler requires `retryable: true` on attempt 1 and allows one retry. |
| missing | Read found no evidence. Hold uncertain submissions for reconciliation. |

The gateway supplies optional display text in `message`. Keep `reason` for program decisions. After four inconclusive checks the gateway publishes `inputHold: {inputId,reason:"evidenceUnavailable",message}` on the header, even with no queued inputs. A receipt read by the producer or another submit rechecks evidence. While held, later submissions return `wait` and remain unclaimed. A transport outage cannot prove non-delivery. For a first Codex start, either a confirmed missing thread or a negative acceptance lookup with an empty native history and no observed work releases ordering. An unloaded thread alone proves nothing. Never infer permission to retry from inactivity.

Gather the conversation before creating a destination and deliver it before the claim is `sending`. A failed delivery is a retryable `notStarted`. A resumed Codex member records the injected range as covered at once, so a retry never injects it twice. A Claude member counts a carried range as covered only when its transcript recorded the input that carried it. A claim stores the timeline position its handoff was read to. The accepted turn covers no other member's turn after that position, so a turn that lands in between is carried with the next message. A turn a model starts itself, such as a scheduled wake, never covers turns it missed. On non-start and at restart, discard unused secondary Codex destinations only if the store has no accepted work, outstanding claim, coverage or timeline entry for them. Then try to delete the discarded native thread, since it may hold injected items. At restart Codex may not be reachable yet, so the thread can stay behind, unlisted. The next claim creates a new destination. Save handoff coverage with the sending claim. Bind the accepted native turn, its switch marker and the resumable member in one transaction so a lost acknowledgement cannot erase the marker.

## Observe

`conversation/subscriptions/set` atomically replaces the whole set using `{threadIds:[...],cursors:[{threadId,epoch,afterSequence}]}`. Include cursors even when empty to opt into public addressing. Keep the old form for legacy Claude subscriptions. Limit 64 distinct IDs. Return `{subscriptions:[{threadId,epoch,watermark,resyncRequired}]}`. Use existing daemon/replayNotifications with threadId, epoch and afterSequence through the watermark, buffering newer events. Resync on gaps. Only live traffic contains text deltas. Keep public IDs in existing notification shapes, private exact execution identity at the gateway. Item ordinals are local to each native member, so a switched chat omits `startedAtOrdinal` from its public item pages and notifications. A single member supplies its own history pages. For mixed histories the public timeline owns order, member identity and switch markers. An item page's `backwardsCursor` reads the chat the other way, across members, from the page's first entry or the one after it. It is null when the page starts partway through a native page. Read turn status, timestamps, errors and content from the exact native turns. Match by member and turn ID, fetching batches concurrently. A failed read or an exhausted scan budget fails the page. If the member history ends without an indexed turn, return its identity, position and marker separately in `rcUnavailableTurns` on the page or thread. Count it toward pagination and continue to older replies. An empty turn with no current activity produces an `rcHistoryUnavailable` status item. Never invent a terminal outcome or an assistant message. Completion notifications group and deduplicate by public chat ID and native turn ID. Clients keep the order of a page and place every other turn by its `startedAt`.

Thread lists show a switched chat once, under its public ID. A secondary member never appears and never takes a page slot, so a page is empty only when no visible chat remains.

## Queue and replay ownership

A native queue mutation and the first switch take the same chat lock. Recheck membership after acquiring it. A switch requires proof the old queue is empty and released. Under that lock the switched queue rejects an input ID already claimed by any producer unless all its receipts prove `notStarted`. It also selects and claims the head under the lock. Deletion can win before the claim. An ambiguous send cannot be removed as an unsent message. Waiting scheduler events stay in the scheduler.

A generation of the Codex control connection owns live events for its observed members. Auxiliary observers still track recovery. Only a new history record can generate a second-order status change. One accepted turn produces one public start and one public completion.

## Automation editor

Automation list entries include an optional `chat` projection with `{gateway_host,thread_id}` for a rule bound to a chat. It runs with that chat’s model. Bound agent definitions use `agent.session_id`, `agent.gateway_host` and `agent.follow_chat: true`. Omit provider, model and effort. Resolve the header at the execution host for display and editing. Preserve constraints and the existing fresh/persistent distinction. Ordinary edits preserve references.
