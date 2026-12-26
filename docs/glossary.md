# Glossary

One line per term, with the type that owns it and the document that holds its contract. When a meaning changes, rename code, docs and user-visible copy together in one change. Names here are the final names of the ownership layers; the ownership-layer rules are in [System architecture](system-architecture.md#ios-ownership-layers).

## Hosts and providers

| Term | Meaning | Owner | Contract |
|---|---|---|---|
| Host | A Mac running one gateway, configured in the app by name, address and credentials | `HostStore`, `HostServices` | [System architecture](system-architecture.md#ios-host-ownership) |
| Host directory | The hosts shared by the user's devices through iCloud Keychain, merged by host ID with deletion tombstones | `HostDirectory`, `HostStore` | [Owned operations](owned-operations.md#credentials-and-transport) |
| Synced preferences | The user's settings every device shares (model and reasoning visibility, new-chat defaults, dictation, voice, theme, account names, drawer order), replicated through every host with the newest change per setting winning | `SyncedPreferenceStore`, `SyncedPreferenceExchange`, `host-daemon-rs/src/user_preferences.rs` | [App](../RemoteCoder/AGENTS.md#workspace-and-hosts-workspace-chat) |
| Gateway | The Rust process on a host that authenticates the app and serves every JSON-RPC method | `host-daemon-rs/src/gateway` | [Gateway](../host-daemon-rs/AGENTS.md) |
| Connection query scheduler | The connection-owned FIFO, running read futures, cancellation and receipt-based deadlines; all client connections share host admission | `ConnectionQueries` (`gateway/transport/queries.rs`), `RequestBudgets` | [Owned operations](owned-operations.md#gateway-and-claude-concurrency) |
| Planned restart | A deploy, installer handoff or other intended gateway stop, announced to clients with WebSocket close code 4012 and shown as an update rather than an error | `Gateway::restart_in_progress`, `GatewayClient`, `GatewayConnectivity` | [System architecture](system-architecture.md#lifecycle-and-recovery) |
| Host availability | Whether a host is connected, connecting, restarting, offline, unreachable, unreachable from this device only, or rejecting this device's credentials, derived once from this device's connection, a fresh peer view and the host's battery role; `HostPresentation` turns it into every surface's words | `HostAvailabilityTracker`, `HostAvailability`, `HostPresentation` | [System architecture](system-architecture.md#host-availability) |
| Relay route | The Tailscale-independent fallback from the app through a VPS and a reverse SSH tunnel to a gateway's LAN listener | `GatewayRoutes`, `relay/`, `scripts/relay.py` | [Relay route](relay-route.md) |
| Execution target | A physical host, with one chat target model and native connection | `ExecutionTargetRegistry` | [System architecture](system-architecture.md#ios-host-ownership) |
| Provider | The agent backend of an execution, Codex, Claude or Gemini | `AgentProvider` | [System architecture](system-architecture.md#agent-providers) |
| Gemini feature list | The features a host advertises for Gemini in Antigravity status | `AntigravityStatus`, `ChatTargetModel.supports`, `Antigravity::health` | [Gateway](../host-daemon-rs/AGENTS.md#antigravity-provider) |
| Account | A provider identity owned by llm-router; the app shows its usage and resets while chats use host-default contexts | `AccountDirectory`, `RouterAccountDirectory`, `host-daemon-rs/src/accounts` | [Provider accounts](provider-accounts.md) |
| Shared Codex | The one managed Codex package a host shares between ChatGPT Desktop, the gateway and external Codex agents | `host-daemon-rs/src/runtime` | [Gateway](../host-daemon-rs/AGENTS.md#codex-runtime-and-desktop) |
| Managed app-server | The version-matched `codex app-server` the gateway starts and proxies | `host-daemon-rs/src/providers/codex` | [Gateway](../host-daemon-rs/AGENTS.md#codex-runtime-and-desktop) |
| Retired profile adoption | Copying legacy Codex history and state into the single host-default runtime, with exact recovery and a forward-only adoption commit | `accounts::codex_migration`, `runtime::accounts` | [Provider accounts](provider-accounts.md) |
| Desktop reconciliation | The gateway's decision to stop and reopen ChatGPT Desktop so it uses the shared Codex | `host-daemon-rs/src/runtime/desktop` | [Host observability](host-observability.md) |
| Compatibility register | The approved ChatGPT, Codex and runtime identity with acceptance evidence | `docs/codex/compatibility.json` | [Compatibility register](compatibility-register.md) |
| Automation management | Viewing and editing the primary service host's service-owned definitions, revisions, and runs across chat targets | `AutomationManagement`, `HostServices`, `host-daemon-rs/src/automations.rs` | [Automations](automations.md) |
| Definition revision | An immutable complete automation configuration snapshot; runtime movement does not create a revision | configs automation service | [Automations](automations.md#definition-history) |

## Conversations

| Term | Meaning | Owner | Contract |
|---|---|---|---|
| Conversation address | Host plus original public thread ID, stable across harness changes | `ConversationAddress` | [System architecture](system-architecture.md#history-and-live-state) |
| Thread | A provider’s durable execution history, addressed by its native ID | Provider adapter | [History and live state](system-architecture.md#history-and-live-state) |
| Native member | One provider thread that belongs to a public chat and retains its own history | Gateway `ChatStore` | [Model switching](model-switching.md#resolve-and-save) |
| Conversation switch header | The public address, saved selection, revision, current execution, observation mode and supported actions | Gateway, mirrored by `ConversationSwitchDirectory` and web `ConversationHeader` | [Model switching](model-switching.md#resolve-and-save) |
| Input claim | Durable custody of a specific submission under a selection revision, independent of provider acceptance | Gateway `ChatStore` | [Model switching](model-switching.md#submit-and-reconcile) |
| Switch divider | The first accepted turn under a changed selection, with context coverage | `turn.rcSwitch`, `HarnessSwitchDivider` | [Model switching](model-switching.md#resolve-and-save) |
| Turn | One prompt and the agent's work until it ends, is interrupted or dies | `TurnRegistry`, `RunningTurn` | [Gateway](../host-daemon-rs/AGENTS.md) |
| Finished turn record | Content-free JSONL record of a terminal turn's identity, outcome, and observed activity and usage | `observability::journal` | [Host observability](host-observability.md#finished-turn-records) |
| Native Antigravity checkpoint | A persisted Gemini context compaction, shown as a compaction item in the conversation timeline | `providers::antigravity` | [Tracing a Gemini turn](host-observability.md#tracing-a-gemini-turn) |
| Item | One element of a turn: a message, tool call, command, file change or question | `ServerNotification` | [System architecture](system-architecture.md#history-and-live-state) |
| Conversation session | The single transcript owner for one conversation | `ConversationSession` | [System architecture](system-architecture.md#history-and-live-state) |
| Change review | One Git comparison of a conversation's folder, shown per file with line comments that go into the composer | `ChangeReviewModel`, `UnifiedDiff`, `host-daemon-rs/src/changes` | [Change review](change-review.md) |
| Change footprint | The transcript row after a settled turn that counts its files and lines and shows them by area | `ChangeFootprint`, `ChangeFootprintView`, `change-footprint.ts` | [Change review](change-review.md#change-footprint) |
| Changes pill | The capsule above the composer that counts lines (files while lines are unknown or zero) in the conversation’s changes view and opens change review; its context menu changes the view | `ChangeSummaryModel`, `ChangeTotals`, `ChangesPillContent`, `ConversationStatusPills` | [Change review](change-review.md#changes-pill) |
| Changes view | A conversation’s synced choice of what its changes pill counts: the newest turn by default, a Git comparison, or Since a start point | `ChangesView`, `ThreadMarks.changesView` | [Change review](change-review.md#changes-views) |
| Start point | A turn boundary (a prompt’s start or a reply’s end) from which a Since view counts the conversation’s own edits | `ChangesAnchor`, `ChangesStartPoints` | [Change review](change-review.md#since-a-start-point) |
| Native transcript container | The Mac scroll surface, cached row placement, bounded row index and scroll-command owner; conversation data remains in the session | `AppKitTranscriptContainer`, `TranscriptRowIndex` | [System architecture](system-architecture.md#history-and-live-state) |
| Logical transcript row | A loaded Mac row's current inputs, cached height/estimate and presentation state, independent of whether its graph is mounted | `TranscriptLogicalRow` | [System architecture](system-architecture.md#history-and-live-state) |
| Transcript row host | A Mac SwiftUI root and current measurement admitted around the viewport or retained by an active owner | `TranscriptRowHost` | [System architecture](system-architecture.md#history-and-live-state) |
| Tool media | An image or PDF a tool call delivered to the agent, kept as a host file and shown as a viewed-media row | `ToolMediaStore`, `ViewedMedia` | [Remote files](remote-files.md#inline-images) |
| Visual | A named HTML object in one conversation, with versions from publication history and state on its gateway | `VisualCatalog`, `storage::visual_state` | [HTML visuals](html-visuals.md) |
| Visuals pill | The capsule above the composer that counts the conversation's loaded visuals and opens their list | `VisualsPill`, `VisualList`, `VisualCatalog.isComplete` | [HTML visuals](html-visuals.md#visuals-list) |
| Live command | A command a visual runs whose output streams in and which ends with its page | `LiveCommand`, `gateway::live_commands` | [HTML visuals](html-visuals.md#live-commands) |
| Try | The agent's script that uses a visual before it is published; a failed try publishes nothing | `VisualTry`, `Gateway::try_visual` | [HTML visuals](html-visuals.md#trying-a-page) |
| Visual context | Facts about a touched visual carried in the user's message | `VisualContext`, `VisualTouches` | [HTML visuals](html-visuals.md#message-context) |
| Verified visual document | The immutable local HTML copy bound to a physical host and digest, reusable offline | `HTMLVisualDocumentStore`, `HTMLVisualDocumentCache` | [HTML visuals](html-visuals.md#document-ownership-and-offline-reads) |
| Visual page admission | The app-wide bounded live-page and waiting-request ownership, including interaction pins | `HTMLVisualRenderer`, `HTMLVisualPageAdmission` | [HTML visuals](html-visuals.md#visibility-interaction-and-cached-geometry) |
| Visual preparation | A screen's bounded work that makes its visuals presentable before the reader reaches them: awaited for opening and revealed rows, near for rows around the viewport, speculative for nearby history | `HTMLVisualPreparation`, `HTMLVisualPreparationHost` | [HTML visuals](html-visuals.md#readiness-and-background-preparation) |
| Visual presentation cache | Persisted layout estimates and encoded snapshots with separate height, image and byte bounds | `HTMLVisualPresentationCache` | [HTML visuals](html-visuals.md#visibility-interaction-and-cached-geometry) |
| Streaming reveal | The ChatGPT-style word fade of newly streamed text, scheduled once per publication and played by background-colored covers under a 30 Hz display link | `StreamingReveal`, `StreamingArrival`, `StreamingRevealCoverLayers` | [System architecture](system-architecture.md#history-and-live-state) |
| Link chip | A Markdown link drawn as a capsule with a site icon or symbol and a semibold label, still a native link | `LinkChip`, `InlineMarkdownText`, `LinkChipRenderer` | [Link chips](link-chips.md) |
| Site icon | A public host's favicon from its root page's metadata, cached in memory and on disk with bounded fetches | `SiteIconStore`, `SiteIconDisk` | [Link chips](link-chips.md#ownership-and-bounds) |
| History window | The bounded slice of a conversation's items the app keeps mounted | `HistoryWindow` | [System architecture](system-architecture.md#history-and-live-state) |
| Checkpoint | The persisted snapshot of a conversation for instant reopening | `ConversationCheckpointStore` | [Persistence and energy](persistence-energy.md) |
| Drawer | The history sidebar across all configured hosts | `ConversationIndex`, `ConversationSidebarProjection` | [System architecture](system-architecture.md#conversation-drawer-order) |
| Conversation search | Drawer search across every connected host's catalog by title and message text, with append-only Titles and Messages sections | `ConversationSearchSession`, `ConversationSearchResults`, `ConversationSearchList` | [System architecture](system-architecture.md#conversation-search) |
| Drawer view | Priority (ranked rows below the pinned ones) or Projects (one foldable section per project), each ending with the Settled shelf, with the Unread Only filter | `ConversationDrawerPreferences`, `ConversationDrawerArrangement` | [System architecture](system-architecture.md#conversation-drawer-order) |
| Drawer rank | A row's tier (needs you, running, unread, recent), recency and settlement, captured when the drawer comes to rest open | `ConversationDrawerRank`, `ConversationDrawerLayout` | [System architecture](system-architecture.md#conversation-drawer-order) |
| Project | The repository or directory a conversation works in, keyed by its Git remote across hosts | `ProjectIdentity`, `host-daemon-rs/src/conversation_projects.rs` | [System architecture](system-architecture.md#conversation-drawer-order) |
| Conversation marks | A gateway's per-host pin flags, read state, purposes, settlements, done suggestions, changes views, mutes and user-chosen-name protection, shared by every device | `ConversationMarksReplica`, `host-daemon-rs/src/conversation_marks.rs` | [System architecture](system-architecture.md#conversation-drawer-order) |
| Purpose | A mark saying a conversation was started by a probe or an automation, so its completions are never unread and probes stay out of the drawer | `ConversationPurpose` | [System architecture](system-architecture.md#conversation-drawer-order) |
| Settled conversation | A conversation in the drawer's folded Settled shelf: settled by hand, or after three days without activity, until new activity, a pin or unread state brings it back. Unrelated to settled Markdown blocks or the slider-settle haptic | `ConversationMarks.isSettled`, `ConversationSidebarProjection` | [System architecture](system-architecture.md#conversation-drawer-order) |
| Early title | The title a new conversation gets 15 seconds into its first turn, written mid-turn through a side question without a judge; Regenerate Name asks for one on demand | `conversation_review/early_title.rs`, `Gateway::regenerate_title` | [System architecture](system-architecture.md#automatic-conversation-titles-and-done-suggestions) |
| Probably done | Jev's suggestion that the latest request is fulfilled, held through its judged activity timestamp; shows a green checkmark without moving or settling the row | `ConversationMarks.isProbablyDone`, `gateway/conversation_review/done.rs` | [System architecture](system-architecture.md#automatic-conversation-titles-and-done-suggestions) |
| Settlement | The mark behind it: `settled(through)` or `active(through)`, compared with the conversation's latest activity | `ConversationSettlement`, `host-daemon-rs/src/conversation_marks.rs` | [System architecture](system-architecture.md#conversation-drawer-order) |
| Chat target | The live state of one execution target: connection, activity, turns, questions and catalogs | `ChatTargetModel` | [System architecture](system-architecture.md#ios-ownership-layers) |
| Window | One scene: its selected target, drawer state and screens | `ChatWindowModel` | [System architecture](system-architecture.md#ios-ownership-layers) |
| Screen | What one window presents for one target: composer, drawer, alerts and transcript subscription | `ChatScreenModel` | [System architecture](system-architecture.md#ios-ownership-layers) |
| Quick action | An App Intent that opens a new chat or Voice Mode, delivered once through the router | `ExternalEventRouter` | [App area rules](../RemoteCoder/AGENTS.md) |
| Share inbox | Files and text the share extension hands to the app through the app group, claimed once by a New Chat in the host's home folder | `SharedItemsInbox`, `RemoteCoderShareExtension/` | [App area rules](../RemoteCoder/AGENTS.md) |
| Take Photo | The system camera for one composer photo, which attaches unsent and saves to the camera roll | `SystemCamera`, `ChatScreenModel.attachCameraPhoto` | [App area rules](../RemoteCoder/AGENTS.md) |
| Question | An agent's asynchronous question with a host-owned answer state | `QuestionReplica` | [Async questions](async-questions.md) |
| Attention summary | The Mac's cross-target view of conversations that need you (an unseen question or waiting input that no settlement covers) and running ones, for the Dock and the menu bar item | `AttentionSummary`, `AttentionCenter` | [App area rules](../RemoteCoder/AGENTS.md) |
| Fork origin | The immediate conversation a fork was copied from, read from the thread's `forkedFromId` (Codex natively; Claude from the gateway's `.fork-origin` record and Gemini from its `native-forks` sidecar). When known, the drawer row shows a branch icon and offers **Open Parent Chat**. A header read can discover a source omitted from list results. | `ConversationHeader.forkedFromThreadID`, `ConversationSidebarRow.forkSource`, `gateway/claude_fork.rs` | [Gateway](../host-daemon-rs/AGENTS.md#claude-provider) |
| Agents | The per-conversation roster of subagents, split into Active and Done | `ConversationAgentsModel`, `ConversationAgentRoster` | [Conversation agents](conversation-agents.md) |
| Other client | A process outside the gateway holding a conversation's session open, such as a terminal TUI; the gateway refuses to resume that session | `host-daemon-rs/src/gateway/takeover.rs`, `ConversationActivity` | [Gateway](../host-daemon-rs/AGENTS.md#gateway-rpcs) |
| Take over | Stopping the other client so the gateway owns the session; the composer's lock panel | `ChatTargetModel`, `ComposerTakeOverPanel` | [System architecture](system-architecture.md#history-and-live-state) |

## Input and voice

| Term | Meaning | Owner | Contract |
|---|---|---|---|
| Side question | A one-off question answered from a conversation's own context and warm prompt cache without changing it, also mid-turn: Claude's `side_question` control request (or a non-persistent one-shot fork without a warm runtime), or Codex `thread/sample`; automatic and requested titles use it | `Gateway::side_question`, `ClaudeSupervisor::side_question`, `ClaudeSupervisor::detached_side_question` | [Gateway README](../host-daemon-rs/README.md#automatic-conversation-titles-and-done-suggestions) |
| Slash command | A composer action on the exact existing conversation; `/compact` invokes native context compaction | `ComposerSlashCommand`, `ConversationSession` | [System architecture](system-architecture.md#composer-drafts) |
| Steer context note | The app's bounded record of the running turn's latest rendered assistant text when a user sends a steer | `SteerContext`, `ChatScreenModel`, `TurnDispatcher` | [System architecture](system-architecture.md#steer-and-fork-context-notes) |
| Queued message | A message waiting in its thread's server-owned queue to run as its own turn after the running one, identified by its `clientUserMessageId`; Stop pauses the queue, Send Now starts one at once and Edit returns a text-only one to the composer | Codex's native queue with the gateway's lease (`gateway/queue.rs`); Claude and Gemini use `QueuedMessages` and `gateway/thread_queue.rs` | [Gateway](../host-daemon-rs/AGENTS.md#gateway-rpcs) |
| Queue hold | A Claude or Gemini queue held after a start failure, with the reason shown beside the entry | `QueuedMessages` | [Gateway](../host-daemon-rs/AGENTS.md#claude-provider) |
| Gemini native fork | An ACP copy used for a side question or a fork from the latest turn, with ancestry and discarded sessions tracked per thread. A fork from an earlier point is a *history copy* instead: the stored turns up to it without a session, so its next turn starts one with that history | `providers/antigravity/side.rs`, `Store` | [Gateway](../host-daemon-rs/AGENTS.md#antigravity-provider) |
| Fork context note | Gateway-authored provenance stating the source conversation continues separately, delivered before a fork's first input | `gateway/fork_note`, Claude input admission | [System architecture](system-architecture.md#steer-and-fork-context-notes) |
| Composer draft | The unsent text and attachments of one conversation, and an unsent draft's setup | `ComposerDraft` | [System architecture](system-architecture.md#composer-drafts) |
| Unsent draft | A New Chat draft with content, keyed `new-chat:<UUID>`, listed in the drawer until sent or discarded | `ComposerDraftStore.unsentDrafts`, `UnsentDraftRow` | [System architecture](system-architecture.md#composer-drafts) |
| Edit as Fork | Editing an earlier sent message in a new unsent draft whose send forks the source through the turn before it; the thread's first message opens a plain New Chat | `MessageEditBase`, `NewChatSetup.ForkPoint`, `TurnDispatcher.ThreadTarget` | [System architecture](system-architecture.md#composer-drafts) |
| Composer document | The ordered text and inline paste references, with one main-actor range-edit owner and native storage while mounted | `ComposerDocument` | [System architecture](system-architecture.md#composer-drafts) |
| Dictation | Speech-to-text into the composer, with a durable receipt per recording | `DictationSession`, `DictationReceipt` | [System architecture](system-architecture.md#composer-drafts) |
| Browser dictation host | Opted-in Mac pipeline and bounded gateway relay for browser recordings | `BrowserDictationRole`, `BrowserDictationFiles`, `BrowserDictationHost`, `BrowserDictationService`, `DictationHosts` | [Browser dictation](browser-dictation.md) |
| Voice Mode | The realtime spoken conversation with a thread's agent | `VoiceCallCenter`, `VoiceCall` | [System architecture](system-architecture.md#voice-paths) |
| Device tool | A registry tool executed by the installation driving the current input, starting with `take_photo` | `gateway/device_tools.rs` | [System architecture](system-architecture.md#device-tools) |
| Turn driver | The authenticated installation that submitted the thread's latest admitted text or voice input; unknown and cleared are distinct; operator and empty-declaration inputs clear it | `DeviceTools` | [Gateway](../host-daemon-rs/AGENTS.md#agent-tools-srcagentstools) |
| Device operation | One invoke and its exact-connection result, cancellation or unknown outcome | `DeviceTools` | [System architecture](system-architecture.md#device-tools) |
| GPT Live | The realtime speech model that Voice Mode and agent calls attach to a thread | `host-daemon-rs/src/voice` | [System architecture](system-architecture.md#voice-paths) |
| Speech relay | The gateway path that keeps speech-provider keys off the phone | `host-daemon-rs/src/voice` | [Gateway README](../host-daemon-rs/README.md) |
| Agent call | A call an agent starts to reach a person, attached to its originating thread | `agent-calls/` | [Agent calls](../agent-calls/README.md) |

## Navigation and platform

| Term | Meaning | Owner | Contract |
|---|---|---|---|
| Live Activity attention | One fleet aggregate over the device's configured hosts of unread finishes (marked when they asked an unseen question) and running roots, each row naming its chat and host, with the running count and any unavailable hosts; its coordinator gateway authors initial content, updates and End | `FleetLiveActivityService`, `host-daemon-rs/src/gateway/live_activity.rs`, `PushService` | [Gateway](../host-daemon-rs/AGENTS.md#push-notifications), [Fleet Live Activity](fleet-live-activity.md) |
| Live Activity coordinator | The capable gateway, preferring the automations authority, that alone holds the fleet activity's token for its lifetime and merges current peer reports | `FleetLiveActivityPlan.coordinator`, `push::live_activity::Sources` | [Fleet Live Activity](fleet-live-activity.md) |
| Voice call Live Activity | The Lock Screen and Dynamic Island activity for one exact call: its title, phase, mute state and the agent's latest line, with Mute and End controls; ended by that call's teardown | `VoiceCallLiveActivity`, `VoiceCall`, `RemoteCoderVoiceCallWidget`, `VoiceCallControlIntents` | [App](../RemoteCoder/AGENTS.md#live-activities-and-widgets-platformiosliveactivities-remotecoderliveactivities) |
| Live Navigation | Agent-driven live-location guidance on the phone | `host-daemon-rs/src/navigation.rs` | [Live navigation](live-navigation.md) |
| LPSE | The Location Push Service Extension that wakes the app for one-shot location | `RemoteCoderLocationPushService/` | [Live navigation](live-navigation.md) |
| Energy state | Normal or conserving rendering and prefetch, chosen from Low Power Mode and thermal state | `AppEnergyPolicy` | [Persistence and energy](persistence-energy.md) |
| App logs | Records the app logs for the host copy: each `AppLogger` call goes to OSLog and a bounded in-memory queue that drains into uploaded segments | `AppLogger`, `AppLogSink`, `DiagnosticsOutbox` | [Host observability](host-observability.md#app-logs) |
| Field telemetry | Process and main-thread CPU, wakeups, footprint, run-loop busy periods and workload sampled with the app state that held, uploaded as versioned batches | `ProcessResourceSampler`, `TelemetryContext`, `DiagnosticsOutbox` | [Host observability](host-observability.md#field-telemetry) |
| Busy period | The main run loop's time from waking to waiting again; one of 250 ms or more is a hang | `MainRunLoopBusyPeriods` | [Host observability](host-observability.md#field-telemetry) |
| Workload | The running turns and streamed text a telemetry sample covers | `ProcessResourceSampler`, `TelemetryContext`, `StreamedTextMetrics` | [Host observability](host-observability.md#field-telemetry) |
| Checkpoint inventory | Content-free retained checkpoint identities, protection, accounted sizes and known composition; untracked values stay unknown | `ConversationCheckpointStore`, `CheckpointInventory`, `TelemetryContext`, `DiagnosticsOutbox` | [Host observability](host-observability.md#field-telemetry) |
| Usage context | The app state a telemetry sample was taken in; absent fields are unknown | `TelemetryContext` | [Host observability](host-observability.md#field-telemetry) |
| Haptic | A named feedback event from the one catalog | `HapticService` | [Haptics](haptics.md) |
| Interface zoom | The Mac's app-wide text and control scale, 80–200 %, set from the View menu and applied as `interfaceScale` | `InterfaceZoom`, `InterfaceScale.swift` | [App area rules](../RemoteCoder/AGENTS.md) |

## Build and operations

| Term | Meaning | Owner | Contract |
|---|---|---|---|
| Build identity | Release version or Dev, full source commit and recorded modification state, shared by app and gateway displays | `BuildIdentity` | [Build stamps](../Config/InfoPlists/RemoteCoder-Info.plist) |
| Gateway scheduling | Best-effort macOS thread QoS, agent child preparation and Darwin-background guard | `platform/macos/scheduling.rs` | [Owned operations](owned-operations.md#gateway-scheduling) |
| Candidate | A built gateway or Codex artifact that has not yet been approved or installed | `just gateway-candidate` | [Owned operations](owned-operations.md) |
| Receipt | The recorded evidence of one build, install or probe run; it proves only what it recorded | `scripts/build_support.py` | [Owned operations](owned-operations.md) |
| Lease | Exclusive, expiring ownership of a mutable mirror, cache or device during an operation | `scripts/build_support.py` | [Owned operations](owned-operations.md) |
| Worker | A private process that carries out an owned operation on behalf of a gateway lease | `agent-calls/`, `dev-tools/` | [Owned operations](owned-operations.md) |
| Acceptance | Evidence that the exact deployed artifact behaves correctly on its real boundary, separate from build, install and launch | per feature contract | [Repository model](repository-model.md) |
