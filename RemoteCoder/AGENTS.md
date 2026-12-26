# iOS App Agent Context

Maintainers: configured hosts, devices and private operational prerequisites live
in the [private operations entrypoint](https://github.com/emileberhard/RemoteCoder-deploy/blob/main/AGENTS.md).

Rules for the iOS client: this directory, `Shared/`,
`RemoteCoderLiveActivities/` and the test targets. The root `AGENTS.md` also
applies, including its engineering invariants. For Swift and SwiftUI technique,
use the `swift-development` skill; this file records only RemoteCoder's
ownership, contracts and known failure modes. `docs/system-architecture.md`
holds the detailed history, recovery, voice and persistence contracts.

## Verify

- The root file decides which checks a change needs. `just install-dev`
  and `just verify` also run `scripts/lint-glass`,
  `scripts/lint-haptics` and `scripts/lint-platform-imports`, which enforce the
  shared glass and haptic entry points and the platform-import boundary below.
- `just mac-test` hosts `RemoteCoderMacTests` in the Mac app. `-hosting-tests` keeps
  it from opening windows, taking focus or starting `RemoteCoderAppModel`, and
  `CFFIXED_USER_HOME` gives it its own Application Support. Preferences and app group
  containers are still the installed app's, so a test passes in its own.
  `just ios-simulator-test` runs `RemoteCoderTests`, which need UIKit or iOS services,
  only when the root policy calls for them. Its scheme skips the startup notification
  permission request in Debug. Both targets compile `RemoteCoderTestSupport/`.
- App layout: `App/` (scenes, `RemoteCoderAppModel`, `ExternalEventRouter`,
  intents), `Workspace/` (workspace, `ChatWindowModel`, per-target registry and
  flows), `Chat/` (`ChatTargetModel`, `ChatScreenModel` and their owners), `UI/`
  (SwiftUI; `Chat/`, `Conversations/`, `Agents/`, `Accounts/`, `Files/`,
  `Settings/`, `DirectoryPicker/`, `DesignSystem/`), `Services/` (needs SpeechKit
  or WebRTC but not UIKit: voice calls, speech, transcription, file and account
  clients) and `Platform/iOS/` (iOS-only bridges: system calls, notifications,
  Live Activities, Live Navigation, audio capture, haptics playback, camera).
  `Platform/macOS/` holds the Mac arm of each same-named seam (a null
  `VoiceCall`, the source-list history sidebar, Quick Look file presentation,
  `ForegroundOnlyBackgroundExecution`), `RemoteCoderMacApp`, its
  `RemoteCoderMacAppDelegate` (owner of the app model, `AttentionCenter`,
  `QuickEntry`, `InterfaceZoom` and `AppKeyMonitor`; launch and termination,
  APNs tokens, the notification-center delegate and the Dock menu) and the Mac
  attention surfaces. Shared code
  calls the seam; a plain `#if os(iOS)` is only for a single modifier or
  property with no Mac counterpart. Prefer one implementation for both
  platforms: an arm exists only for a missing platform API or a measured
  per-platform difference, and an improvement that works on both replaces
  both arms rather than leaving one platform on the older version.
  `lint-platform-imports` rejects UIKit, ActivityKit, CallKit, PushKit,
  LiveCommunicationKit, CoreHaptics and GoogleNavigation imports outside
  `Platform/`, `Services/`, the extension roots and its named bridge list, and
  any UI framework import in `Core/`. Its `SEAM_DEBT` list is debt to shrink,
  not a place to add files.
- An indefinitely repeating symbol animation goes through `WorkingSymbol`;
  `scripts/lint-symbol-effects` enforces this in `just verify`:
  the iOS arm runs UIKit's variable-color effect on a `UIImageView` and the
  Mac arm draws the symbol still. A SwiftUI `.symbolEffect` that repeats
  re-renders its window every frame on both platforms. On macOS 27 one working
  sidebar row cost about 40% app CPU plus as much again in WindowServer, also
  while another app was frontmost, and the same effect on an AppKit
  `NSImageView` still makes about 18 Core Animation commits a second per
  symbol. On iPadOS 27 a working row in the persistent sidebar held the app at
  about 118 commits a second while a reply streamed. The UIKit effect runs on
  the render-box animation thread; with the other 1 October changes the same
  window fell to 70 commits a second. The composer's spinner runs in the
  render server with no app commits. The timeline's live label uses the shared
  `shimmer(isActive:)` modifier: SwiftUI owns text layout and accessibility,
  while one shared native gradient moves under the same content's alpha
  mask on both platforms, requesting a 30 Hz maximum and preferred rate.
  The Mac bridge stops the gradient when its window closes, detaches or becomes
  occluded, even when AppKit retains the view
  ([Thinking presentation](../docs/thinking-presentation.md#mac-rendering)).
  Decoration policy and central row visibility
  gate the effect; removal stops it immediately. A running `TimelineView`, even
  a periodic one, keeps the display link re-evaluating the view graph; the
  earlier SwiftUI dots cost about 2 s of main-thread time per 41 s streamed
  reply (October 2026, perf-sim), and the UIKit symbol effect's first use took
  a 160–350 ms frame.
  Use neither for a repeating transcript decoration. Mac decorations
  stop while macOS reports their window occluded: `WindowVisibility` feeds the
  occlusion state into the chat's `SurfaceVisibility`. Hiding the app occludes the window,
  but with Stage Manager on, a covered window stays visible as a live
  thumbnail and keeps animating.
- Controlled UI previews follow the fixture rules in
  [`docs/performance-replay.md`](../docs/performance-replay.md#controlled-ui-previews).
- Show proposed or changed UI in context. Renders, mockups and design
  variants put the component inside `ChatScreenPreview`
  (`UI/Chat/ChatScreenPreview.swift`), which surrounds it with the real header,
  transcript layout, status pills and composer and a realistic mock
  conversation, unless the user asks for the component alone; a component in a
  vacuum is hard to judge. Write one `#Preview` per variant, as the harness's
  own previews do, and render the file with `just ui-previews <file>`. Screens
  outside the chat use their own real container the same way.
- The Mac interface zoom is `InterfaceZoom`: View → Actual Size (⌘0), Zoom In
  (⌘+ and ⌘= through `AppKeyMonitor`, preserving the active layout’s Shift
  translation) and Zoom Out (⌘−), 80–200 %, persisted
  per Mac. `InterfaceZoomCommands` is app-level and separate from the
  window-level `ChatCommand` list. The delegate's zoom reaches every window,
  Settings and Quick Entry as `\.interfaceScale`; on iOS it is always 1.
  macOS has no Dynamic Type, so shared and Mac UI set fonts with
  `scaledFont(_:)`, fixed control frames and readable widths with
  `scaledFrame`, and metrics with `@InterfaceScaledMetric`
  (`UI/DesignSystem/InterfaceScale.swift`); `scripts/lint-interface-scale`
  rejects `.font(` and `@ScaledMetric` outside `Platform/iOS/`. Other derived
  sizes (ring diameters, the sidebar column width, the composer's `NSTextView`
  font) multiply by `interfaceScale` themselves. Menus, the toolbar and other
  system chrome stay native size.
- `Core/Sources/RemoteCoderCore/` owns platform-independent production sources.
  Both the app target and the Swift package compile those exact files; do not
  copy them back into the app or introduce a test-only implementation. Add pure
  logic tests under `Core/Tests/RemoteCoderCoreTests/`. App-model, SwiftUI, WebKit and
  AppKit tests belong in `RemoteCoderMacTests/`, UIKit and iOS SDK integration tests in
  `RemoteCoderTests/`.

## Public configuration

`Config/RemoteCoder.xcconfig` owns example bundle, App Group, CloudKit and signing
defaults; ignored `Config/Local.xcconfig` supplies operator overrides. Derive
extension identifiers and runtime group/container access from the same settings.
No private runtime seed or Maps key is required to compile basic chat. Maps stays
unavailable without a key. Resolve
automation authority through reported physical `hostname`/`automationsAuthority`,
never a personal hostname or display-name heuristic. Missing capability evidence
stays unavailable. Keep the full maintainer values in the private operations
entrypoint linked above.

## Workspace and hosts (`Workspace/`, `Chat/`)

- `docs/system-architecture.md`, *iOS ownership layers*, draws the tree and
  lists each invariant's owner. `RemoteCoderApp` holds one `@State` root in
  `App.swift`, `RemoteCoderAppModel`, which owns the `ChatWorkspaceModel`, the
  `VoiceCallCenter`, the `ExternalEventRouter` and the device-wide services.
  The chat root (`ChatRootView`) owns bootstrap and teardown and forwards scene
  phase, notification taps and token updates.
- `ChatWorkspaceModel` owns one `ChatTargetModel` per configured execution target
  (one per host), through `ExecutionTargetRegistry`.
  - A model's host, gateway client, history and metadata services,
    conversation index and `HostDirectories` are fixed
    for its lifetime. Switching hosts only changes which model is presented;
    other models keep their socket, draft, selected conversation and running
    turns.
  - A hidden model with no running turn, voice call or open drawer stays off
    the network: it defers the foreground refresh and its LAN move until it is
    shown. Fan-outs start with the visible model.
  - Each scene's `ChatWindowModel` owns its own selected target, drawer state
    and one `ChatScreenModel` per target. A screen shows one unsent draft
    (`newChatDraftID`); windows do not own drafts, and at most one screen per
    target holds a given draft.
    The key window's selection is mirrored into `HostStore.activeHostID`, the
    persisted last-used host, so Shortcuts, direct exec and workspace
    navigation agree on it. Both providers use the physical host default.
  - The workspace records the visible conversation's `ConversationAddress`, or
    its absence for New Chat, and bootstrap reopens it from the persisted
    history headers (the gateway only when the header is not cached). A
    launching notification tap or any navigation before the header arrives
    supersedes the restore, and nothing is recorded until it has settled.
  - `models` is the one authoritative, observed registry. Replacing a model
    (an endpoint or token edit keeps the host id) invalidates the views bound to
    it. There is deliberately no second lookup cache.
  - `reconcileHosts()` adds models for new hosts and relabels renamed ones
    (`GatewayHostConfiguration.hasSameConnection` ignores the display name). It
    retires a model whose endpoint or token changed instead of rebinding it.
- `HostStore` syncs the host list through iCloud Keychain (`HostDirectory`,
  contract in `docs/owned-operations.md`, *Credentials and transport*). A host
  absent on one device is added, never deleted elsewhere; only an explicit
  deletion's tombstone removes it. Installation tokens, incoming-call identity
  and the active host stay per device. Enrollment-only `rcs1.` capabilities sync
  in the directory so each receiving device can enroll; they never authorize
  a normal connection. `HostStore` owns publication, enrollment and captured
  endpoint fences; app-owned host observation requests the existing sync task.
  Enrollment completion is device-only. Explicit credential replacements
  advance the directory's independent credential revision and only their exact
  source installation may fill a cleared capability. Retry IDs derive from
  the persisted device, endpoint and authority, never from a new retry UUID.
- **Synced preferences.** `SyncedPreferenceStore` (owned by the workspace)
  replicates the user defaults keys in `ChatWorkspaceModel.syncedPreferenceKeys`
  through every host's `preferences/*` (host-daemon-rs `AGENTS.md`). Each
  host's `SyncedPreferenceExchange` reads and pushes when it connects, and the
  workspace asks the connected hosts again on app activation and on every
  change to the replica, including one received from another host; a
  disconnected host catches up when it connects. The defaults keys stay the one
  local value store, so owners keep writing them normally: the store diffs the
  synced keys against its versioned replica on each defaults change, and the
  newest change per key wins on every device. A value present before a device
  first synced is adopted at version 0 and never published, because earlier
  versions wrote defaults into these keys; it stays on that device until a
  change made anywhere replaces it.
  - Persist only a user's choice to a synced key. A fallback or default the
    app computes stays in memory (`VoiceCall.effectiveVoice`,
    `AppThemeStorage.loadSelectedThemeID`); writing it would overwrite the
    choice on every other device.
  - A value from another device is written to defaults, then
    `RemoteCoderAppModel` reloads the owners that cache it in memory. An open
    blank chat keeps its setup; a changed new-chat default applies to the
    next new chat. A new
    synced key needs its owner's reload there unless every reader reads
    defaults on demand. A reload applies the owner's default for an absent
    or unparseable value and writes nothing back: owners apply reloads to
    their in-memory state, not through the setters that persist a choice.
  - Device-local by design: Mac zoom and quick entry,
    working directory per host (host ids are per device), drawer
    folds and filter, and push and installation identity.
- **Retirement is fenced synchronously.**
  - `ChatTargetModel.beginRetirement()` runs before the model leaves the
    registry. It marks the model retired, closes its `OwnedTasks` set to new
    work and cancels every task in it (bootstrap, warm-up, timeline-seed,
    history invalidation and the rest; a slot clears itself when its task ends
    and a replaced task never clears its successor's slot), and cancels the
    `TurnDispatcher`'s sends, steers and Stops. It ends a voice call only if that host
    owned it. `retire()` then closes the socket and the host directories,
    and joins every admitted task, replaced ones included.
  - Every suspension point in `prepareIfNeeded`, `handleScenePhaseActive` and
    turn dispatch rechecks the fence on resume. Late work therefore cannot
    restart polling, send a turn, or publish into the replacement that now owns
    the address.
  - Old and new models share host-scoped files, so this ordering is what stops a
    predecessor from overwriting its successor's state.
  - After admitted work and draft submissions drain, target retirement awaits
    `ComposerDraftStore.retire()`. The store finishes pending saves, retires its
    persistence actor and releases the context/container owner. Later storage
    operations fail with the typed retired error; synchronous editor operations
    surface that error without applying changes.
- Foreground work carries a scene generation. A pass that resumes after the app
  went to background stops instead of re-arming prefetch, polling and
  transcript refresh, and `handleScenePhaseBackground` cancels the fan-out.
  Every scene phase also starts a workspace pass that supersedes the previous
  one. Each phase change runs in its own task, and the background pass awaits
  each host in turn, so a pass still in flight when the app returns must stop
  before it backgrounds the remaining hosts; one once disconnected a hidden
  host's socket while the app was on screen. `.stopLoops` runs only while
  the reducer's scene is not live, so a late background batch cannot stop the
  loops a reactivation started.
- Bootstrap, pull-to-refresh, drawer visibility and scene-phase fan-out run at
  most `refreshConcurrency` hosts at a time (`BoundedFanOut`), key target first,
  on a sliding window: each worker takes the next host as it finishes, so one sleeping
  laptop delays only itself. A failing host keeps its cached rows and owns its
  error. Every fan-out task is owned, so `teardown()` can cancel it.
- Launch identity, cluster and agents reads reuse `BoundedFanOut.hostLimit`
  (three). The owner enforces their shared deadlines: two seconds for launch
  identity and ten seconds for cluster/agents refreshes. Cluster refreshes
  coalesce matching inputs and fence replaced generations. Agent rows, hierarchy
  and lookup indexes are prepared off the main actor, bounded to 512 rows per
  host and published at most once per 80 ms with generation/revision fences.
- HostStore persists a verified source-to-target identity journal in its protected
  snapshot before importing. The journal fences source and target stores and
  connection edits until one serialized operation imports, persists canonical
  configuration, migrates preferences and recordings, and retires source files.
  Launch completes the journal offline before opening model stores; local I/O
  failure retains the fence and a visible error. Foreground/reconnect retries the
  same owner. Receipt markers belong to that journal, never authorize adoption
  alone, and canonical hosts without a journal do no identity I/O at launch.
- Placement acknowledgements admit the exact header through ConversationList,
  including children outside recent history. Visible agents models refresh both
  parents; an in-flight read coalesces acknowledgements into one trailing refresh
  and cannot publish its pre-acknowledgement rows.
- `ConversationAddress` (host UUID + thread id) addresses everything, because
  thread ids are unique only within one gateway. Every row, selection check, pin
  command and action route carries the host. The pure
  `ConversationSidebarProjection` ranks rows below a Pinned header
  (`ConversationDrawerRank`) or groups them into project sections, with the
  composite address as a stable tie-break, and hides the host label while only
  one host is configured.
- Host-local state lives under `RemoteCoder/hosts/<host uuid>/`
  (`HostStorage`) or behind a host-suffixed defaults key. That covers
  the conversation index, conversation metadata, thread-header cache, token
  usage, usage snapshot, voice history, working directory and the conversation
  marks replica (pins, read state, purposes and settlements).
- `HostScopedStateMigration` splits pre-multi-host state once, moving only items
  with one provable owner. Anything ambiguous is reported as a limitation, never
  copied onto every host.
  - It is synchronous and runs from `ChatWorkspaceModel.init`, before any
    consumer can read host state. A migration that once ran later was silently
    overwritten by the very stores it meant to seed.
  - The pin and working-directory defaults initialize synchronously. The
    conversation-index actor defers its one-time disk load to its first isolated
    operation.
  - It reads through `ConversationHeaderStore.cachedThreadIDs` and
    `ConversationIndex.legacyEntriesSynchronously` and adopts into the real
    per-host files, so the live actors load already-migrated state.
- There is no shared working-directory fallback. `LocalConfiguration.codexWorkdir` is one
  machine's path, so only the host that owned pre-multi-host state adopts it.
  Other hosts resolve their own remote home
  (`adoptRemoteHomeAsWorkingDirectoryIfUnset`), and the header offers
  "Choose Folder" until they have one.
- Device-wide services stay single but are host-aware:
  - `AccountRetirementMigration` imports every UUID enrollment folder into its
    host before target construction, off the main actor. Preserve draft identity,
    setup and import receipts; merge checkpoints through their existing owner.
    Discover folders independently of loaded hosts; release each host after its
    import attempt. Journal checkpoint imports before consuming sources.
    Honor earlier Claude completion; reclaim completed
    folders only after the checkpoint store adopts protected recovery bytes intact
    under the canonical conversation, counting them in its budget and retaining
    source identity; invalidated imports keep local records and require authoritative
    history. Restart cancelled
    imports before admitting their hosts' models.
    Independent New Chat slots and restored windows retain their setup.
    Preserve pending mark IDs and order. Scope old read-all operations with the
    gateway's immutable retirement scopes, including the default scope once
    before model admission. Keep cached marks metadata, but require a full marks
    read advertising `supportsRetiredScopeRead` before its read coverage becomes
    known or pending edits flush; a delta cannot clear that requirement. Failed imports retain sources, stop after
    three attempts and surface a workspace issue. Old serialized
    addresses never restore an enrollment connection.
  - **Completion routing.** `TaskCompletionRouting` sends a completion tap to
    the host the payload names, and the payload always names one. If that host
    was deleted, the tap is unresolved, because another gateway with the same
    thread id is a different conversation. There is no lookup by thread id and
    no fallback to the visible host's smart match. Question alerts use the same
    routing; tapping one opens the conversation and reveals the card.
  - **Notification presentation.** Broker/APNs delivery is the sole alert
    source; socket lifecycle and replay update state without creating banners.
    `ForegroundNotificationPresentation` and the workspace use one bounded,
    persisted event ledger for proven owners; unknown host never
    deduplicates distinct deliveries. `CompletionNotificationOverlay` attaches
    one non-key, touch-passthrough window to the SwiftUI scene, above sheets and
    full-screen covers; expiry starts when its banner renders and pauses while
    it is touched. A swipe in any direction, projected by its release velocity,
    dismisses it, and the UIKit pan cancels the banner's button, so only a tap
    opens the conversation. VoiceOver gets Dismiss and Escape. Foreground alerts,
    including generic and malformed payloads, use this in-app surface. Exact
    open host/thread matches stay silent. Explicit audio may
    play its sound without another visual surface. Inactive/background delivery
    uses the system surface; activation and socket replay never create banners.
    UIKit state is sampled after off-main payload preparation, and inactivity
    clears the banner synchronously. Notification taps own a task/generation,
    prepare the exact thread without changing selection, then commit behind a
    navigation fence. A newer tap or explicit navigation invalidates old work
    (`supersedePendingNavigation`). On the Mac, "active" means frontmost
    (`NSApplication.isActive`) and the foreground surface is the system banner
    (the Mac arm of `ForegroundNotificationSurface`); exact open matches still
    stay silent.
  - **Mac attention surfaces.** `AttentionCenter` observes
    `ChatWorkspaceModel.attentionInputs`, publishes the pure `AttentionSummary`
    only when it changes, without reading selection, loading, project or
    captured drawer state, and sets the Dock badge to the known count of unseen
    questions that no settlement covers (`docs/async-questions.md`,
    *Attention*; no badge while no count is known or the count is zero). The
    Dock menu and the menu bar item (`AttentionStatusItem`) list at most eight
    conversations, those needing you before running ones, both classified by
    `ConversationDrawerRank`, so a request that settlement covers never needs
    you; `AttentionCenter` rechecks when the next uncovered request turns
    three days old and when the system clock changes. They name the hosts
    whose activity is unknown instead of counting them as idle.
    Every action goes through `ExternalEventRouter`. The menu bar item is an
    AppKit `NSStatusItem` that changes its image only when "needs you" flips and hosts
    the panel only while it is open, in the non-activating `FloatingPanel` that
    quick entry also uses: it takes key focus without activating the app and
    closes when it loses it. A SwiftUI `MenuBarExtra` re-rendered its label in a
    loop with the menu bar's appearance, costing up to 364 ms of main-thread
    time per second while the transcript scrolled.
  - **Live Activities.** The workspace owns one `FleetLiveActivityService` for
    all hosts. Target hints (turn count, connect, disconnect and
    `daemon/liveActivity/fleet/changed`) schedule one coalesced pass; it is
    described under *Live Activities and widgets*.
  - **Audio.** Audio has one route. Hiding a host completes its in-flight
    dictation into its own draft and releases the microphone. The voice surface
    follows `VoiceCall.callOwner`, the target whose thread the
    call is bound to, not the sidebar selection. `RemoteCoderAppModel` creates
    the one `VoiceCallCenter` and passes it to the workspace and every model;
    its `CallSystemBridge` owns the `ConversationManager`.
  - **Logs.** `DiagnosticsOutbox` follows the visible host.
  - **Field telemetry.** `RemoteCoderAppModel` creates the one
    `TelemetryContext`, which projects existing state for
    `ProcessResourceSampler` and the MetricKit state domains in
    `AppPerformanceDiagnostics`, and owns only that observation. Features never
    report their state to telemetry; extend the projection instead. See
    [field telemetry](../docs/host-observability.md#field-telemetry).

## Gateway client and history (Core `Gateway/`, `Conversations/History/`, `Wire/`)

- `GatewayClient` is the actor that owns the WebSocket JSON-RPC connection.
  It uses `CodexAppServerV2.JSONRPC.*` envelopes and v2 models for `thread/*` and `turn/*`.
  - Each host's `GatewayRoutes` orders the gateway's published `lanEndpoint`
    first on Wi-Fi or Ethernet, then the configured address, then the relay.
    `GatewayNetworkMonitor` shares one path monitor across route owners and stops
    it after the last retires. Status, used interface types, LAN availability
    and gateways while using Wi-Fi/Ethernet change routing identity; cellular
    gateway churn preserves penalties. Stream termination is installed before
    asynchronous registration; terminated subscriptions are never retained.
    `GatewayClient` races them, replaces a stalled route with a standby
    connection, and hands idle connections to a preferred route on connect,
    foreground, the idle edge, every network path change and every 30 s off
    LAN, all without reporting a disconnect. `GatewayRoutes` owns the gateway's route
    sessions, and gateway HTTP, including account requests and log uploads,
    goes through `GatewayRoutes.send`. Speech follows
    `GatewayRoutes.preferredRoute()` through SpeechKit sessions that the
    route's `SpeechRelayTransport` configures and pins
    (`docs/system-architecture.md`, *LAN route*, *Relay route*, *Switching
    routes* and *Speech relay*).
  - Timeouts are per request, so one slow call cannot tear down unrelated work.
    Ordinary RPCs get a short timeout and history reads a larger one.
    `thread/start`, `thread/resume` and `thread/fork` allow up to 150 s, because
    Codex may create a shell snapshot and initialize MCP during setup.
  - Cancelling or timing out a sent request removes its local waiter and, only
    when that socket's `daemon/ready` advertises `capabilities.cancelRequest`, sends `$/cancelRequest`
    with the exact request ID on the same connection generation. The gateway
    alone decides whether the request is cancellable; commands and passthrough
    requests ignore it. A terminal `requestCancelled` response needs no local
    waiter.
    `GatewayRequestRecovery` owns at most three capacity retries with exponential
    backoff and jitter inside the original request deadline. Only typed retryable
    capacity errors qualify, proving that work was not admitted; cancellation
    stops recovery. Prefetch and foreground callers share the same request and
    recovery policy when their reads coalesce.
  - The notification stream is a bounded `AsyncStream`. It lets the app reattach to remote turns after reconnect,
    even turns this process did not start.
  - `TurnRegistry` retains the last known agent grouping when an activity
    snapshot reports `agentOwnersCoverage: unavailable`, merging positive incoming
    links over retained ones. `ConversationActivity` derives parent activity from
    current child execution coverage; an idle child retains its grouping without
    implying work, and unknown child activity stays unknown. Complete ownership
    replaces it, including an empty map. An absent coverage field means complete
    for older gateways.
  - Claude content subscriptions come from the existing `ConversationSessions`
    retained-set owner, including live weak bindings. Selection, binding,
    eviction and invalidation publish revisioned intent to this connection.
    One owned sync task serializes replacements and settles the latest intent
    before initialization and reads proceed. Successful sets are acknowledged;
    rejection/timeout leaves an explicit failed state and never tears down the
    socket or blocks history/replay reads. An unchanged rejected set is not
    retried on that connection; a changed valid intent or reconnect can retry.
    Unknown-method codes (`-32601`, or older gateways' `-32600`) mark the
    connection unsupported until reconnect, preserving legacy content fanout.
    On a conversation-switching gateway the set also carries switched chats the
    gateway observes, of any thread prefix, and opts into public addressing
    with `cursors`; older gateways still receive only Claude ids. After a
    reconnect the first set carries the pump's replay position for every
    resubscribed chat, and chats the reply marks `resyncRequired` reload
    through the `historyGap` path.
    The compatibility register owns its removal condition. Stale results cannot
    acknowledge a different intent. The 64-thread/512-byte ID checks reject
    locally before sending, without truncation or blocking initialization/reads.
- `DeviceToolHost` (Core `Gateway/`) owns one running device operation across all
  host connections. Platform tools are injected; iOS registers
  `take_photo`, and the Mac declares an empty list.
  - Every connection declares tools after initialization. A declaration failure
    is non-fatal. Invokes and cancels are notifications; the
    receive loop awaits only admission, never tool execution or result delivery.
  - Operations check their deadline before starting and retain exclusivity until
    cancellation cleanup finishes. Cancel and disconnect apply only to the exact
    connection generation. Results use that generation and never reconnect to
    deliver into a replacement connection.
  - `AgentPhotoCapture` (`Platform/iOS/Camera/`) requires an active scene and
    camera permission. It captures back then front for `both`, using the chosen
    back lens and front wide. Its short-lived video-only session leaves the
    shared audio session unchanged and runs on a dedicated serial executor.
    `ImagePreparation` encodes bounded inline JPEGs. Both captures finish before
    `GatewayUploadClient` uploads originals to the invoking gateway, reserving
    eight seconds before the operation deadline for result delivery. Results
    contain images only, in capture order; upload failures stay in `detail`.
- `GatewayHistoryService` is the actor that owns history pagination for
  both providers, including forks.
  - One thread-wide `HistoryWindow` holds fifty-item `thread/items/list` pages
    and `thread/turns/list` metadata behind a single older/newer cursor pair.
  - `HistoryWindow`, `HistoryPageCache` and `HistoryReadScheduler` bound
    retained pages, bytes and concurrent reads.
  - Every history read starts with `ConversationSession.beginHistoryRead()`,
    which captures its base window and start order. Tail and reset reads apply
    only in start order; directional pages rely on their cursors.
  - `HistoryPageCache` persists the assembled tail window, with freshness outside
    its content identity; actual page timestamps remain on disk for overlap
    ordering. Cached overlaps that would replace different items or metadata must
    refetch before applying: an unchanged verification may be newer than the saved
    timestamp. Cache format 3 makes older builds discard files requiring this validation.
    Bounded write-order stamps and a monotonic floor outlive payload
    eviction. Raw cursorless pages are memory-only; cursor-addressed
    older pages retain their disk cache. Wire result byte counts seed window
    budgets; spliced pages remeasure retained content.
  - Browsing never resumes a thread or requests full history.
- `Core/Sources/RemoteCoderCore/Wire/AppServer/` holds wire models for the app-server
  protocol v2, namespaced under the empty enum `CodexAppServerV2` to avoid
  Foundation collisions (`Thread`, `Notification`). They are the source of truth
  for gateway messages (`CodexAppServerV2.JSONRPC.Message`) and live
  notifications (`item/started`, `item/completed`, `turn/plan/updated`, …).
  `JSONValue` carries protocol fields that are intentionally arbitrary JSON.
- History for both providers uses thread-wide `thread/items/list` pages and
  `thread/turns/list` metadata with opaque directional cursors, including
  forks. Live notifications stay authoritative for current activity. Fork boundaries come from canonical turn
  and item identity, never a full-history reverse lookup.
- `ConversationIndex` is the actor-backed store mapping Codex thread ids to
  local conversation UUIDs, so resumes and completion routing never rely on
  heuristics.
- `ConversationMetadataService` owns acknowledged metadata and a durable local
  outbox through typed `conversation/metadata/read|update` RPCs. Its one task
  retains separate refresh and flush demand; unchanged reads still reconcile
  observations and pending edits. The memory-only snapshot validator covers the
  exact acknowledged map. Incremental changes go through `acknowledge(_:for:)`,
  which invalidates the validator; a full refresh replaces both together. The gateway owns
  `~/.remote-coder/session-metadata-v2.json`, content validators, revisions,
  idempotency and cross-process locking. Stale edits need explicit conflict
  resolution; [Metadata authority](../docs/owned-operations.md#metadata-authority)
  owns refresh coalescing and compatibility.
- `ConversationHeaderStore` is the actor-backed, per-host cache of known
  `ConversationHeader` values and the last successful refresh. Its retained window
  holds at most 1,024 root conversations; a delegated agent thread is admitted
  only while it is protected (visible, live or asking), and the saved window is
  restored as saved, so an open child reopens offline. Protected threads precede
  pins, then the browsed page, then recent headers, so a page never evicts a pin.
  `ConversationList` owns that policy; the store applies the count bound when
  it loads a file. Previews keep at most 512 characters at the header boundary, which
  bounds each row. Eviction persists incomplete coverage, never a complete or empty
  list. Older discovery (Load Older Chats) advances each provider's own cursor
  and promotes the fetched page into the window; a manual refresh returns to newer coverage.
  Missing pins remain exact-address open controls while their headers are unread.
  Protected-header recovery reads at most 32 addresses per pass and backs off
  failed admissions from 30 s to 10 min in a bounded 1,024-entry map; explicit
  manual refresh clears that delay. Stored ancestry is unresolved/root/child;
  only definitive evidence survives as root or child, independently of temporary
  classification-cache eviction. Native spawn/parent evidence remains native.
- **Notification pump.** The global notification stream is consumed off the
  main actor.
  - `GatewayNotificationRouting` filters uninteresting methods, extracts turn
    identity and decodes typed payloads in a `@concurrent` pump. The pump hands
    every turn event straight to its `ConversationSession`; the main actor sees
    only lifecycle events (`turn/started`, `turn/completed`, `item/started`,
    `item/completed`) and non-turn events. Streaming deltas never touch it, and
    transcript snapshots reach it only through the selected session's snapshot
    stream. Session mutators therefore return nothing, with two kinds of
    exception: `submit` returns its snapshot so a send shows its row before
    the transcript scrolls to it, and `merge` and the question merges return one
    because their callers read its content.
  - Each target model owns one `GatewayEventPump`, which holds the pump task, the
    generation, a monotonic notification cursor and gap recovery, and hands
    events to the model through `GatewayEventSink`. The pump replays after
    it on every restart and advances it to the replay response's latest sequence
    after applying the batch. Disconnect replay routes its whole batch off-main,
    then applies the routed events in order, one main-actor apply per event.
  - `daemon/ready` opens each connection and carries its epoch, provider
    health and Gemini status. `GatewayClient` keeps the current connection's
    latest ready and yields it first to a stream subscribed after it arrived: a
    pump stopped for the background restarts after the foreground pass has
    already reconnected, and clears those values when it starts. The pump
    applies each ready frame once, by its wire receipt, so a gap restart on the
    same connection never reapplies open-time values over newer ones.
  - The stream is `bufferingNewest(512)` and can drop older stamped frames. The
    client finishes the stream once buffered values drain, keeps the lowest
    dropped sequence as a replay floor and emits a `historyGap` connection
    event; the pump enqueues the gap and, on its restart, reads the floor from
    the client and replays from just before it. The same event stream reports
    connects and disconnects to the model, so nothing polls the client.
  - `GatewayClient` owns the reconnect schedule (`GatewayReconnectPolicy`):
    failed attempts wait jittered (50–100 %) steps of 1, 2, 4 … 60 s, capped at
    4 s for 45 s after an observed gateway restart, and a connection that lived
    30 s resets it. A lost connection shorter than that counts as a failure; one
    the app closes itself, such as on backgrounding, never delays the next
    connection. A request during the wait joins the scheduled attempt
    within its own deadline or fails fast with the last attempt's error; the
    pump waits until cancelled. Foregrounding or a network path change
    expedites one attempt at most every 5 s. Each attempt logs its trigger,
    step, routes and outcome. A reconnect waiter awaits its timer task from a
    `@Sendable` operation, which is load-bearing: Swift 6.4.2 `-O`, the
    `.xcode-version` pin, drops the return hop from a caller-isolated closure
    whose last suspension is a continuation. That left `connect` running off
    the actor and crashed 4.64.1 and 4.65.1
    ([tracker #387](https://github.com/emileberhard/tracker/issues/387)).
    Debug builds and the Core suite cannot show it. Until the pin moves to a
    compiler with the fix (Swift 6.4.4 has it), keep continuations out of
    closures that isolated code passes to `withTaskCancellationHandler`.
  - Active turns are inferred from lifecycle notifications and the pushed
    activity snapshot, so history spinners and timelines stay live after a
    force-quit and relaunch.
- **Lifecycle.**
  - Each model's lifecycle is one `TargetLifecycle` reducer (Core/Workspace).
    Scene phase, presentation (`setPresentation`), the active-work count, a
    voice call, grace expiry and retirement are its events, and the model
    performs the effects it returns. `BackgroundExecution` is the platform
    seam: the iOS arm owns the background assertion and the grace timer, and the
    macOS arm never backgrounds, so its model keeps its connection.
  - On `.background` with active tasks and no voice call, a 25 s background
    grace keeps sockets up for quick app switches. An idle model disconnects at
    once, and an active voice call keeps the connection.
  - While `.active`, a loop probes recent headers every 15 s and reads the full
    recent window about every five minutes. It runs while any of the target's
    windows shows the drawer
    (`TargetPresentation.drawerOpen` aggregates them). Opening it requests only
    newly added question scopes, and closing it narrows them while
    `QuestionReplica` keeps up to 32 known counts current, so an unchanged
    reopening publishes nothing; the workspace's
    bounded fan-out then reads each host's activity and stale list before
    starting its loop. Explicit refresh and managed unarchives bypass the prefix
    shortcut. Reconnect marks the list stale, reading immediately only for an
    open drawer or failed/deferred refresh. `ConversationList` invalidates
    provider comparison coverage after a cancelled aggregate read. The discovery
    bounds and comparison contract live in `docs/system-architecture.md`,
    *History and live state*.
  - After 1 s of continuous drawer visibility, the same loop requests warming
    of unsettled drawer conversations in rank order
    (`ConversationDrawerRank`; delegated agent threads, and probe threads the
    drawer hides while they are not running, excluded) at background
    priority, running turns included, so a visual an agent posts in a
    conversation that is not shown is prepared after its header
    revision moves; there is no per-item hook. Completed coverage is filtered
    before each pass. Each gets its opening tail
    in the history page cache, trusted while `HistoryWarmLedger` holds a read of
    that exact header revision, or without a ledger entry while the stored tail
    is newer than the thread's `updatedAt`. History coverage completes even when
    visual preparation is unavailable. A newly usable preparation context
    explicitly requests missing visual work from ledger-retained references without
    loading tails; conversations without visuals need no context-specific work. The ledger
    retains completed history and references across unfinished preparation, and its
    absent-entry observation changes only on eviction or clear. The target
    retains requests arriving during an active pass. Incomplete renders wait
    for another legitimate request, and cancellation never marks success.
    Background warming must not cancel near-viewport preparation demand.
    [HTML visuals](../docs/html-visuals.md#readiness-and-background-preparation)
    owns capability, coverage and rendering completion. The top two, while
    no turn runs there, also get a session and pre-rendered Markdown in
    `RecentConversationCache`, but only into free slots, so warming never
    evicts a conversation the user opened, and their agent lists are read
    without a cached agents model, running turns included, so the subagents
    pill is there on open. Keep retained coverage within `HistoryWarmLedger`'s
    capacity and the page cache budget: eviction must not cause repeated warming
    of unchanged history. Reducing speculative coverage must pass the same
    ahead-of-opening visual readiness checks as the existing coverage.

## Conversation state and transcript

- **One owner.**
  - `ConversationSession` (Core `Conversations/`) is the sole transcript owner.
    Live and replayed notifications, pending submissions and bounded history
    merge into synchronous `ConversationState` transitions. `turn/start` returns
    only the turn id, so nothing but the pump writes a second transcript.
  - The main actor publishes only snapshots matching its selected actor
    identity and revision.
- `ConversationProjection` derives action groups between user/assistant
  boundaries. Within each turn, consecutive image views and image `rcMedia`
  share one row after their tool activity. Documents split the run at their
  original media index. Preserve occurrence identity by item ID and index,
  including duplicate paths. Search resolves every member.
  `ChatScreenModel.gallery` owns the open snapshot across row eviction and
  clears it on a transcript change. One system sheet shows its photo or its
  grid. `HostImagePreviews` bounds decodes and cached bytes across sizes. Keep image preparation and collage packing off the main actor.
  - Do not restore mutable segment anchors, read-baseline message replacement,
    or separate live and history timeline writers.
  - Exact `clientUserMessageId`/`clientId` reconciliation preserves the local
    row and presentation identity across early empty pages and lost
    acknowledgements.
  - Re-projection is per turn. `ConversationState.turns` is a `TurnTable` that
    stamps every turn write with a process-wide unique counter. A window change
    that moves its tail reach or newest turn bumps `windowStamp`; any other
    coverage change re-stamps only the turns it covers differently. Turn inserts
    or removals bump `membershipStamp`.
    `ConversationSession` owns one `ConversationProjection.Memo` and threads it
    through `render`. When ordered turn IDs exactly match the loaded window,
    each turn depends on its stamp and its predecessor or oldest edge status.
    Mixed and aliased turns keep order and membership as global inputs.
    Changes to global inputs (including conversation and thread identity,
    expanded anchors, `windowStamp` and steer or queue status) discard the whole
    memo, which holds at most one entry per current turn.
  - Per-turn projection may read only its own turn and those global inputs.
    Question inventory, summary mapping, voice hang-up ordering and edge
    placement belong to the assembly pass. Never write back an unchanged turn: every write re-stamps it
    and forces a re-projection. History merges and checkpoint restores store
    through `TurnTable.storeIfChanged`, so a repeated read re-projects only the
    turns it changed; live events write directly because they always change
    their turn and must not pay a whole-turn comparison per delta.
- Codex item notifications and native pages share `startedAtOrdinal`. Completion
  updates content without moving an item's first position; older
  completed-only recordings fall back to recorded order.
- A turn's place in `ConversationState.order` follows the start time the gateway
  gives it, never its items or its arrival; switched chats and turns without
  items have no ordinals. `placeTurns` is the only owner: the loaded window keeps
  its own order, every other turn goes by its start, a local send follows the
  turn before it, and queued sends stay last. `trim` drops a turn older than the
  window. "Finished without a reply" is claimed only for a turn that holds an
  item and is not cut by a window edge.
  Claude joins gateway identities with provider UUID/message-block ids through
  its durable index. Both adapters feed the same owner.
- Timeline liveness comes only from runtime gateway and processing state.
  Provider history may keep `inProgress` after an interruption, and that alone
  must never animate "Thinking". A turn missing from authoritative activity
  snapshots for at least one second clears stale turn state, even when
  transcript recovery fails.
- A send reacts at the tap. `ChatScreenModel.dispatch` clears the composer
  (`ComposerDraftStore.beginSending`) and publishes the local row before
  saving anything or contacting the gateway, then saves the submission
  (`ConversationSession.persistSubmission`) before the gateway sees it, so
  recovery never sends it twice. Until that save succeeds, draft saves keep the
  outgoing text, so a crash loses nothing. A failed save removes the row; once
  no earlier send can still fail, the failed messages return in the order sent,
  ahead of anything typed since and after any IME composition. An ordinary
  message reads "Sending" only while the gateway has not accepted it after
  0.5 s, then "Not sent" (rejected) or "Unconfirmed" (uncertain).
- `ChatScreenModel.dispatch` captures steer context synchronously at send, before
  its first await, from the running turn's latest rendered assistant row through
  `ChatMessage.markdownSource(rendered:)`. `SteerContext` owns the bounded tail;
  `TurnDispatcher` adds it only to `turn/steer.additionalContext`. Keep notes out
  of user text, local submissions and ordinary turn starts. The wire key and
  provider envelope contract live in `docs/system-architecture.md`, *Steer and
  fork context notes*. Do not add viewport or reveal tracking for this capture.
- On a definitive late-steer refusal, restore the captured composer fragment
  and attachments to their original draft ahead of newer edits. Keep the failed
  row until the draft is saved. Never start a turn from the refusal.
- A steer appears once. A canonical `userMessage` names the send in
  `clientId` or `mergedClientIds`. A `turn/steer` response means that the
  gateway handed it to the active provider. Codex and Claude attach it after
  the running tool batch. Antigravity sends a concurrent ACP prompt to the
  active native session. Until then the local row is not an action-group boundary: it
  renders after the turn's live group, so running work stays in that group,
  and reads "Steer pending" (active turn), "Not sent" (rejected) or
  "Unconfirmed" (uncertain, or the turn ended first). The canonical item makes
  it a "Steered" boundary at its received position.
- Stop interrupts, then continues with the input the turn never took. Both
  providers discard a stopped turn's untaken steers. `TurnDispatcher` retains
  the exact turn's continuation until its matching `turn/completed`, successful
  full Stop response (including cleanup), and all already in-flight steer RPCs
  settle. A failed or cancelled Stop never continues. Only accepted, untaken
  messages marked `wasSteered` can continue; the original unconfirmed prompt
  cannot. One steer keeps its client identity; several merge into one message
  that replaces their rows (`ConversationState.takeDiscardedSteers`). If
  quiescence or retirement revokes dispatch while that merge persists, the
  merged receipt persists as "Not sent", retaining its input and attachments
  across Keep Open and cold recovery. With no such steer, a thread whose
  gateway serves its queue reads that queue and starts the first FIFO entry,
  including messages queued by another device. Failed queue reads stay unknown.
  Stop with nothing pending ends the work; retirement cancels the continuation.
- A queued message lives in its thread's server-owned queue, never in an
  app-side execution queue. Codex uses its native queue. Claude uses the gateway
  queue when `host/info.claudeQueue` is true, and Gemini uses it when the host
  advertises `queue` in Antigravity status. The composer uses
  `ChatTargetModel.supportsQueue` and reads resolve available support through
  `queueSupport`. A host known to lack support unconfirms its receipts.
  Its submission carries a queue receipt;
  its row stays in its own `local-` turn below every turn that starts before it
  (`ConversationState.ensureTurn`) and reads "Queueing", "Queued", "Not sent"
  or "Unconfirmed". Codex's `thread/queue/add` is not idempotent, so an
  uncertain add is never resent on either provider. Membership comes only from `thread/queue/list`, matched by
  `clientUserMessageId` and read after `thread/queue/changed`, on opening and
  after a failed action, behind a read fence. Absence unconfirms a receipt only
  when the same read confirms the thread idle, because a started entry leaves
  the queue before its canonical user item arrives. A restored receipt is
  unconfirmed until listed. The canonical `userMessage` with the matching
  `clientId` moves the row into its turn as an ordinary first message. Stop
  pauses automatic queue dispatch after an interrupt. A queued row
  offers Send Now (`thread/queue/start`, only while no turn runs), Edit and
  Remove from Queue (`thread/queue/delete`). Edit (`TurnDispatcher.editQueued`,
  offered only for `ChatMessage.restorableComposerContent`, so never for images
  or files) deletes the entry first; after the acknowledgement it appends the
  text to the draft after a blank line (the whole draft when nothing is typed)
  and saves it, and only then drops the row. A delete that finds the entry
  already started reconciles and leaves the composer alone; a draft that cannot
  take the text turns the row "Not sent". A kill before the save leaves the
  receipt, which restores as an "Unconfirmed" row with its text. A held Claude
  queue's reason reads "Paused: …" once, on the first listed local row without
  its own error.
- A delivery failure stays on its own row: the label carries the submission's
  `deliveryError`, including a failed Send Now or Remove from Queue on a queued
  row. The transcript has no separate error rows; restore drops the local
  error notices older builds wrote; a queue start that fails without a local
  row raises a conversation alert. A "Not sent" row offers Remove
  (`ConversationSession.removeNotSent`): it deletes the write-ahead record
  first (`ConversationCheckpointStore.discardSubmission`), then the submission
  and its `local-` turn; a failed deletion keeps the row and raises an alert.
  Remove from Queue applies the gateway's acknowledged removal first, then
  deletes the record, because a confirmation save may have failed to absorb it.
  A send's item records the latest observed position when admitted
  (`Item.placedAfter`), so a failed or unconfirmed send keeps its place after
  the turn it followed when history reloads around it. Queued rows carry no
  position and stay below every turn. Histories without positions keep the
  earlier ordering.
- Action-group durations use their own observed boundaries; a user message
  bounds them when the agent received it (`completedAtMs`), not when it was
  sent. Missing timestamps stay unknown.
- The [change footprint](../docs/change-review.md#change-footprint) is its own
  row from ConversationProjection's settled turn and its `TurnEdits` record.
  Group and total it there, never in the view. The row owns the open area and
  estimates its height with arithmetic only. `ReviewPresentation` carries the
  tapped file to the sheet or inspector without changing the saved comparison.
- Live agent timeline bubbles show tool calls, commands, file changes and
  plan/diff updates while a job runs, then fold into an "agent worked for X"
  summary. The timeline uses `item/started`/`item/completed` and filters
  high-frequency deltas and internal events. Event rows use compact spacing and
  caption-scale type.
- `ConversationAgentsModel` owns one shared refresh for each retained conversation.
  Selection, the roster and warmer share it and reuse successful reads for
  15 s; a roster Stop or placement change bypasses freshness. Up to 32 callers
  can await that refresh; further callers reuse its eventual published state.
  All waiters share that RPC's capacity recovery within its original request
  deadline, and the RPC is cancelled when its last waiter leaves.
  Cancelling the last waiter cancels its RPC. The automatic selection probe waits
  for the transcript tail; an opened roster reads immediately. Failed reads
  retain old rows with an error, and unread lists never show No Agents. The 15 s
  freshness window only controls reads; the UI never changes just because it
  elapsed.
- **Questions** (`request_user_input_async`) render as `QuestionCard` rows. Read
  `docs/async-questions.md` before changing them.
  - The host owns resolution. `QuestionInventory` is its epoch- and
    revision-scoped replica in `ConversationSession`, and pagination only
    controls row visibility.
  - `QuestionEditor` owns one address-scoped form. Ordinary submission receipts
    own sending, admission and confirmation. Partial replies keep original
    indices, and all answer text goes through the standard `turn/steer` or
    `turn/start` path.
  - The earliest actionable question drives the composer banner and the
    separate drawer badge. Off-page questions open an address-bound sheet.
    Close changes presentation only; Dismiss commits host state without sending
    model input.
  - Selection requests only newly added scopes. Binding a session without ready
    question coverage also requests that exact thread, because prior attention
    reads may have run before the session existed. Ready sessions reuse their
    replica; host invalidations and reconnect retain their full refresh paths.
  - Unknown state offers Refresh, never an inferred pending prompt. Summary
    previews never pin an unpositioned question to the transcript tail.
- **Message actions** on iOS appear only for settled assistant replies with
  a placed visual. Other iOS messages use context menus without a footer.
  Mac retains hover actions for ordinary messages. Keep the controls outside
  the visual hit area. A reply split around published visuals carries one
  marker-free action target on the last part only. Keep the original authored
  UUID for Fork, the ordered prose fragment IDs for Copy, and the
  publication version for Share. A standalone tool has no authored target.
  Preserve the content view's identity when controls appear and account for
  eligibility and height in Mac row inputs and estimates.
- **Fork from Here** comes from the projection's `ConversationSnapshot.forkBoundaries`.
  The final assistant bubble of a completed turn, with its history tail loaded,
  forks through that turn. In a conversation whose host advertises
  item forks for its provider (`host/info.claudeItemFork`, `host/info.codexItemFork`,
  `host/info.antigravityItemFork`, which also stands for every switched chat),
  every other settled assistant bubble with canonical turn and item identity, also
  in a running turn, forks through its item; `ChatScreenModel.forkBoundaries` drops
  those for other hosts, whose cutoff includes the whole turn, so their
  intermediate replies, active turns and pages with newer items must not offer it.
  User bubbles, streaming replies and tool-delivered (`delivery: async`) messages,
  which have no model-visible record of their own to cut after, never offer an
  item fork.
- An earlier user bubble offers **Edit as Fork** only when the projection proves
  its edit base (`ConversationSnapshot.editBases`, carried in `TranscriptRowInputs`):
  a sent, non-steer turn head that is fully restorable
  (`restorableComposerContent`) in a turn the history window holds or a live turn
  after a window that reaches the tail, and either the thread's first message
  with the start of history loaded or after a loaded, canonical, finished turn.
  A send that creates a thread asks the target to reconcile that thread's tail:
  a fork once its turn is accepted, so it shows its inherited turns, and a new
  thread once its first turn completes, because its history is not written
  before; its turns then become editable without reopening. It opens a
  new unsent draft holding that text whose `NewChatSetup.forkPoint` names the
  source thread and that previous turn; the first message gets a plain new chat
  with the same folder and settings. Nothing forks on tap: the send passes
  `TurnDispatcher.ThreadTarget.fork`, which calls `thread/fork` through that turn
  and starts the turn on the fork. A fork draft's folder is fixed, and so is its
  provider unless the source is a switched chat. There the draft starts with the
  model that answered the edited message (`GatewayClient.answeringSelection`), and
  the send saves the draft's choice in the fork before submitting. A refused
  choice keeps the fork and leaves the message Not sent in it.
  A failed or refused fork leaves the row Not sent and the draft keeps its fork
  point, so the next send forks again; it never falls back to `thread/start` and
  is never retried automatically. `ChatScreenModel.shownDraftForkSource` exposes
  the source of the shown fork draft.
- `ConversationCheckpointStore` persists canonical checkpoints with revision and
  generation guards. Derived timelines are not persisted. The legacy timeline
  reader keeps old local activity for migration and rollback, but all new
  writes go to the checkpoint store.
  `DiskRecord` remembers proven exhausted history shedding until that source is
  written, loaded or invalidated. Failed/unknown reads never prove exhaustion.
  Inspection reuses an owned database connection when one exists.
- **Transcript.** `docs/system-architecture.md`, *History and live state*, owns
  the mechanism: identity, mounting window, scroll intent, follow mode, edge rows
  and rendering. Read it before changing layout or scrolling. This file keeps only
  what must not come back:
  - `ChatTranscriptView` builds rows and forwards history demand. On iOS the
    page's `TranscriptScrollContainer` alone decides which rows are hosted,
    where they stand and when the content moves; the model never waits for
    scroll rest. Keep the measured status control height above the page.
    On Mac `AppKitTranscriptViewport` stays in the window across switches.
    Only its active `AppKitTranscriptContainer` handles input, layout and
    scrolling. Reusable quiescent children stay hidden and suspended until
    selected or evicted. Defer host layout requests while suspended. Keep the
    viewport outside per-visit SwiftUI identity. The session reading position
    remembers which send needs top alignment when a surface is rebuilt.
    Consume explicit row commands once by token on the screen, independently
    of the search highlight and the session bookmark. The identity changes
    only on explicit switches (resume, fork, new chat), never when a draft gains a
    session id mid-turn, and a switch publishes identity and `streamItems` in one
    main-actor tick.
  - An ordinary iOS chat switch starts at the real tail even on a cached or
    cross-host return. Follow belongs to the mounted visit. Keep reading
    anchors within that visit and honor explicit row requests. A touch without
    scrolling and layout changes must leave the user's intent alone.
    On iOS, sending invokes the down arrow’s animated latest action. A user
    resting short of the arrow threshold waits for actual tail growth.
    Keep the reader still once the arrow appears. Mac retains its session
    bookmark and top-anchored send.
  - Neither app uses `LazyVStack` or a SwiftUI document layout: SwiftUI's lazy
    estimates stranded tall transcripts in blank space, and an eager stack can
    only grow while nothing moves. The containers take the bounded loaded
    window as logical geometry and host only the viewport, its runway and
    active owners. Never eagerly measure the loaded history to populate heights.
  - On iOS, content above the reader grows into negative content coordinates.
    `contentInset.top` opens that range and `commitGeometry` keeps the still
    row's coordinate, so an insertion writes no offset and cannot stop a flick
    or a drag. Never shift the offset to compensate for inserted rows, never call
    `setContentOffset(_:animated: false)` while the content moves (it kills the
    flick), and keep one screen of open range above an older edge: extending the
    range while a finger holds the content past its end makes it jump.
  - Do not reintroduce per-delta SwiftUI scroll corrections, persistent pixel
    anchors or competing scroll owners.
    On Mac the container alone writes clip bounds for commands, committed
    size-change follow and canonical-row restoration after layout. Its index
    and offsets remain unobserved. Composer paging uses `TranscriptScrollHalt`
    to reach that same container and notify policy once before moving.
  - Never add a UIKit gesture recognizer to the iOS container that recognizes
    alongside the rows' own. Each scroll then pressed the row control under the
    finger and played its haptic. Taps on the transcript use SwiftUI's
    `simultaneousGesture`.
  - iOS mounts rows by time, not by count: visible rows first, then the nearest
    ones, until a frame's budget is spent. Rows wait for their prepared render,
    never for scroll rest. A streaming publication updates its own row's host.
    A page leaving the window keeps its hosts, so a return rebuilds nothing. New environment dependencies of a row belong in
    `TranscriptHostEnvironment`; safe areas arrive through `setInsets` and
    rebuild no row.
  - Visibility has one owner per platform, the container's bounded row index. Mac
    owns a `TranscriptLogicalRow` per loaded row and one `NSHostingView` per
    admitted `TranscriptRow.id`, diffed by
    `TranscriptRowInputs`. Unchanged inputs keep their roots. Each row reports
    only its measured size; the container owns cached heights and native
    placement, without a SwiftUI document layout, mailbox or origin anchor.
    Row-local rendering must trigger commits even without a representable
    update. Prepends extend document bounds upward around the first surviving
    reading row, keeping previous content frames exact. Boundary headers may
    move above the new prefix. Interior growth moves only later rows, never
    replacing or explicitly laying out unchanged roots. Environment invalidation belongs
    to `TranscriptHostEnvironment`; new row environment dependencies must be
    represented there unless their existing observable owner updates them.
    Native display-linked sampling emits only membership changes and semantic
    height/threshold changes.
    `TranscriptVisibility` owns bounded per-row state. Only entering or leaving
    rows change visibility. The membership set and row-state registry are
    unobserved, and rows evicted from the logical source are pruned. Native runway decisions use the
    first visible index position and cached prefix budgets. Follow and
    phase policy stay outside transcript-body observation. Mac has no
    `scrollTargetLayout`, `ScrollPosition` or SwiftUI scroll-geometry modifiers.
  - Mac row hosts contain no `.help` or `.tooltip`: native dynamic tooltip
    hit testing walks hosted trees on each wheel event. Tooltips on the jump
    button and other chrome stay outside those hosts. The document uses its
    row index to hit-test only the row under the pointer, caching the weak
    result by document point, indexed host identity, row frame, root revision
    and render revision. Reuse requires the result to remain in that host's
    hierarchy and be less than 100 ms old on a monotonic clock; hits never renew
    its creation time. Unrelated layout passes do not invalidate it. SwiftUI
    resolves every cache miss; do not replace its traversal with native subtree
    pruning because it lazily creates text interaction views. Clip-bounds changes
    clear the cache, as does the local monitor before application dispatch of
    wheel, left/right/other mouse-button down, drag and up, and pressure events.
    Nested tracking loops bypass that monitor. Row-local changes outside the
    keys can leave a stale cursor answer until expiry; expiry schedules no cursor
    update itself. Preserve selection,
    clicks, menus, drag/drop and horizontal overflow. Route only vertical wheel
    hit tests to the native document; never override `scrollWheel` on the scroll,
    clip or document view. Harness-only responsive-scrolling opt-out is for
    synthetic input and does not compile into production.
  - Mac admits visible/command rows before one viewport of preparation,
    retaining hosts until two viewports away. Speculative hosts share a 96-host
    cap; visible and pinned owners take precedence. Admission stops after four
    hosts or 4 ms of measured synchronous work per display frame. One fenced
    task prepares at most 32 desired message renders. No idle full-window
    preload or SwiftUI reveal barrier remains. Commands require the target's
    current host measurement, not an older cached height.
  - `TranscriptRowPresentation` retains code folding, timeline expansion,
    Mermaid source choice and question presentation while a logical row stays
    loaded. Answer drafts remain in `QuestionEditor`. Active presentations,
    first responder and the last interaction pin their host; partial previews
    must not inherit or prune canonical row presentation. Cancellation and
    teardown stop preparation, native sampling and input work and restore
    cursor rectangles.
  - Bubbles observe only their `RenderedMessageStore` entry through the store
    subscript. The screen and drawer must not read the render dictionary.
  - Never make `RenderedMarkdownBlock` comparison content-based or use its
    version as `ForEach` identity. Streaming text never animates per revision
    (`contentTransition(.identity)`); word reveals stay in
    `StreamingRevealCoverLayers` and must not change the
    text or its layout while they play. Do not fade covers with Core Animation
    animations: per-word animations hold a ProMotion display at 120 Hz whatever
    frame-rate range they request. An assistant message without a render
    shows a blank line, never raw Markdown. `RenderedMessageStore` keeps its
    serial worker, source and state matching, retirement, deadlines and bounds
    together.
  - `dev-tools/AGENTS.md` documents the streaming-motion measurement.
- **HTML visuals.** [HTML visuals](../docs/html-visuals.md) owns the contract.
  The workspace owns one device-local `VisualMicrophone` across hosts and
  windows. Never sync its choice or derive it from app-level microphone access.
  Only live, visible main documents with both WebKit origins matching their
  version can use it. Keep preview and preparation sensor access disabled.
  Keep a separate origin per version. Resolve only manifest paths in the scheme
  handler, admit verified complete files to the shared host budget and never
  cache a partial response. The preview uses the same handler without live privileges.
  Canonical `rcVisual` tool items are projected by `VisualCatalog` from loaded
  publication history. Only the exact standalone assistant marker after a
  publication in the same turn places its row. Never render a visual from raw
  Markdown alone. Publications without marker metadata retain their historical
  tool position. Tool result images use tappable thumbnails.
  The workspace
  `HTMLVisualRenderer` owns what windows share: page admission, the raster
  budget and the snapshot, height and raster caches. Each `ChatScreenModel`
  owns one `HTMLVisualPreparation` with its layout context, demand, lane, waits
  and preparation surface, so window and conversation state never leak into
  another window's preparation.
  - `HTMLVisualInlineHeight.fits` decides once per occurrence and version
    whether a newest publication renders inline or as `VisualOpenRow`, against
    `HTMLVisualPreparation.transcriptFit`, the transcript's largest
    unobstructed height at the current width; the row stays closed until that
    height is known. A closed row admits no page and holds no raster. The Mac
    row estimate applies the same rule once the height is known, and native
    measurement corrects rows estimated before it.
  - On iPhone, occurrence visibility gates first live admission only. A new
    occurrence in the opening viewport skips the scroll settling delay. Preserve
    near-viewport preparation and the existing lifetime of loading/live pages;
    earlier retirement can reset arbitrary JavaScript and form state.
  - A `WebPage` backs at most one `WebView`. Only the host that claimed a
    preparation surface renders it; never render a shared page from a second
    view.
  - `VisualStateStore` caches acknowledged JSON text off the transcript path.
    Lost connectivity invalidates known state. `VisualViewerModel` owns one
    viewer per window: its screen closes it when the screen loses presentation
    or retires. `VisualTouches` owns transient send context and
    `ComposerAttachment` owns pins. Typed sends, page sends and fix requests
    attach context through the same dispatch preparation.
  - On iOS the viewer is the window's one `appFullScreenCover`
    (`VisualViewerCover`), zoomed from the caption's open button
    (`chromeTransitionSource`). Its
    composer is a second `ChatComposerView` on the same `ComposerDocument`
    with its own focus, presentations and namespace, mounted only while Point
    is on, the draft holds pins on that visual or dictation records or
    transcribes; both editors share the
    document's storage and either may unmount first. A newly mounted editor
    takes ownership of edits only on a visible surface. The document owns the
    selection: an editor that takes over edits, by activation or when the owner
    unmounts, adopts it, and only the owner reports changes to it. The iOS
    editor on a hidden surface neither takes focus nor sends, and resigns focus
    when its surface is hidden; a covered composer keeps its text field while
    recording.
    While the cover is up the chat surface counts as not visible, its transcript
    counts as covered for older-history reads and seen marks, and its alerts
    defer to the cover. Mac uses `VisualViewerInspector` beside the chat
    composer.
  - Each instance owns its user content controller from `rcVisual` registration.
    Page retirement removes that handler before clearing the page; failed creation
    also unregisters it. Bridge callbacks capture capabilities, never view values
    that retain `PresentedRaster` and its pixel reservations.
  - Readiness waits are bounded by `renderReadinessTimeout` and are recovery,
    not proof. Pixel demand (awaited presentable visuals and the near set
    around the visible rows) is planned nearest first to fit the raster
    budget and pinned; reveal waits need geometry only, and speculative
    warming never decodes. Energy conservation drops only speculative work;
    the preparation host feeds the policy to admission before preparing.
  - Opening a conversation never waits for HTML visuals. A cold block shows
    its placeholder until it can draw, and only a placeholder a visible row
    actually showed fades out; never animate warm content, the live/snapshot
    handoff or the block's height.
  - The renderer never evicts a raster that is pinned or still held outside
    its cache. Hold an `HTMLVisualPreparedRaster` only while presenting it;
    any other reference keeps its pixels in the budget. Never store one
    directly in `@State`: on the iPad, rasters cleared from `@State` stayed
    alive in offscreen transcript rows and exhausted the budget, so the
    occurrence keeps it in its `PresentedRaster` holder.
  - A superseded raster (a newer capture is stored) stays drawable but is not
    prepared: decide readiness with `currentRaster`, draw with
    `presentableRaster`.
  - Sharp rasters come from their own 16 MiP budget and belong to the
    presenting occurrence's `PresentedRaster`. Request one only while the
    transcript is idle, so motion never commits a new image, and drop it when
    the row leaves visibility.
  - The screen cancels its preparation demand when it resets rendering or
    retires. A new caller of preparation work must keep that fence.
- **Images.** `ImagePreparation` (`Services/Images/`) is the one serial actor
  for app decoded-image work: display thumbnails and the device tool's bounded JPEGs.
  - Thumbnails decode at display size and have no full-resolution fallback.
  - Composer photos are files. The picker, Take Photo, paste, Mac drop and
    share sheet all enter `FileAttachmentImports`; no path sends images inline in
    `turn/start`. `UploadStaging` passes every staged file through
    `AgentImageFiles` (Core `Files/`), which converts HEIF, TIFF and camera
    RAW, detected by content, to JPEG and leaves everything else untouched.
    Attachments keep their selection order however staging finishes.
  - A draft saved by an earlier build may hold `legacyImage`; resuming the draft
    uploads its bytes as a file in its place (see the compatibility register).
    `AttachmentThumbnail` reserves its aspect ratio before loading.

## Chat screen and composer (`UI/Chat/`, `Chat/`)

- `ChatRootView(workspace:)` is the scene root. It attaches its
  `ChatWindowModel` on appear and detaches it on disappear, and owns workspace
  bootstrap and teardown and forwards scene phase, settings changes,
  notification taps and APNs token updates, so every host reacts, not just the
  presented one. `ChatScreen` renders the window's selected `ChatScreenModel`
  (composer, drawer, alerts, transcript subscription). The transcript is
  identified by host and conversation.
- `ChatLayoutObservation` owns passive iOS safe-area diagnostics at this root,
  independently of haptics and native presentation anchors. Geometry and lifecycle
  events feed its `ChatLayoutRecorder`; it never mutates views or polls. Existing
  presentation hooks provide best-effort precursor coverage. Remove this recorder
  and its hooks once the safe-area collapse is diagnosed and fixed. See
  `docs/host-observability.md`.
- **Header.** `ChatHeader` is the one header, shared by the chat toolbar
  (`ChatScreenToolbar`) and Voice Mode; each supplies its leading and trailing
  controls.
  - The header groups the working folder and host name in one centered,
    two-line control. That control (`active-host`, "Running on <host>") exposes
    the full folder as its accessibility value and opens the directory picker.
    It shows "Choose Folder" when the host has no working directory. Host
    selection is available in both the drawer and the directory picker.
  - A visible clock control (`open-conversations`) opens the drawer. A
    horizontal drag also works, but a gesture alone is unreachable for VoiceOver
    and UI automation.
  - New chat (`new-chat`) starts a new chat on tap. Holding it, or its "New Chat
    in Home" accessibility action, starts one in the host's remote home folder.
    The Mac `TapHoldButton` is a plain click, so there only the accessibility
    action remains.
  - Picking a different working directory immediately starts a fresh
    conversation, so a session never spans repositories. On an unsent draft
    it changes that draft's folder instead.
- **Mac window toolbar.** `ChatScreenChrome` is the platform seam for the
  header: the iOS arm keeps `ChatScreenToolbar` as a top inset, and the Mac arm
  puts the chat into the detail column's window toolbar instead.
  - The title is the conversation's sidebar title (or "New Chat"), and the
    subtitle uses the host and conversation folder. A missing folder in a
    conversation is unknown. Only a new chat uses the working directory default.
  - Back appears for an agent child. New Chat starts in the current folder.
    Its menu groups Choose Folder, Home, favorites and named hosts. Direct
    destinations use the window's deferred switch and focus the new draft.
    A favorite on the same host changes an unsent draft’s folder in place.
    Home clears the previous path until the host resolves it. A later folder
    choice takes precedence. Choose Folder retains the picker’s semantics.
  - Give New Chat and the inspector priority in overflow. Label Changes and
    reflect inspector visibility in its toggle. Choose Folder and Stop remain
    available through toolbar customization. Changes
    and its menu command share `ChatScreenModel.canReviewChanges`.
  - It is a customizable `toolbar(id:)` with stable item ids, grouped with
    `ToolbarSpacer`, on system toolbar glass. `AppMenu(trigger: .toolbarItem)`
    leaves a toolbar menu in the system style. The connection edge glow appears
    only while not connected. Find spans the detail column below the toolbar.
- **Conversation details.** `ConversationDetailsPresentation` uses the iOS
  review sheet or one resizable Mac inspector outside the split view. Its
  Details, Agents and Changes selection is per window (`@SceneStorage`). Keep the
  width and selection across chat switches. Details reads the active chat's
  folder, model, reasoning, context and loaded visuals. A visual takes over
  the column until closed, preserving the previous selection or hidden state.
  ⌥⌘B toggles the inspector. ⇧⌘D opens or hides review. Passive navigation
  shows cached change counts without fetching patches. `ReviewPresentation`
  matches both conversation and client before displaying or inserting notes.
  Cancel reads on dismissal and owner changes, never on tab or visual changes.
  The Mac window measures space outside both panes. When their minimums
  cannot fit together, the last pane opened takes priority. Restore only
  displaced panes when space returns. History follows actual visibility.
- **Subagents.** On Mac, the pill and Show Subagents (⌥⌘J) toggle the
  inspector’s Agents pane. Keep the verified parent and siblings visible on
  opening a child. Resolve the parent’s roster on its own host and keep actions
  attached to their exact owner. On iOS the pill opens the floating roster.
  Both share the Active and Done sections ([Conversation agents](../docs/conversation-agents.md)). A row opens
  the agent's conversation through the ordinary conversation switch, as do
  agent events in the parent's timeline through `agentConversationOpener`. A
  child conversation shows `SubagentHeader` ("Subagent of" its parent) in place
  of the folder header and Back returns to the parent. A child that accepts
  input (`ConversationHeader.acceptsDirectInput`) keeps the ordinary composer; a
  read-only child shows `SubagentControls`, with its model, in place of it.
  Roster rows show each agent's model. Ask Parent switches to the
  nearest ancestor that accepts input and appends to that thread's draft in
  `ComposerDraftStore`, never to a read-only conversation. There is no separate
  agent navigation state or detail page.
- **Status pills.** `ConversationStatusPills` is the transcript's bottom bar
  above the composer, on both platforms: the changes pill (`review-changes`),
  the subagents pill (`open-agents`) and the visuals pill (`open-visuals`),
  each shown only while it has something to show, sharing `StatusPill`'s glass
  capsule. The visuals pill and, on iOS, the subagents pill toggle one
  floating `StatusPanelList` at a time above the pills. The changes pill
  (`ChangesPillModel`) reads the newest turn's `TurnEdits` from the loaded
  history and makes no request. It opens
  [change review](../docs/change-review.md#changes-pill): the sheet on iOS, the
  inspector on the Mac. The visuals pill counts `ChatScreenModel.visuals`, the loaded
  history's `VisualCatalog`, with a `+` unless the window reaches both the
  verified newest history and the thread's start (`VisualCatalog.isComplete`) ([HTML visuals](../docs/html-visuals.md#visuals-list)).
- User and assistant bubbles render Markdown blocks. Block gaps, heading
  margins and list spacing read `interfaceScale` in the rendering views; zoom
  changes layout without reparsing Markdown or changing block versions.
  User bubbles draw the same theme tint and opacity as Liquid Glass as a plain
  fill. The Neutral and Paper tints adapt to the opposite appearance to keep
  the fill visible against the transcript background.
  - On the Mac, `TranscriptInteractions` adds the desktop affordances: message
    text is selectable, the bubble menu offers Copy (plain text from the
    rendered blocks), Copy as Markdown, Share and Fork from Here, a code block's
    menu offers Copy Code and Save As… (`CodeSnippetFile` names the file from
    the fence language) and its header drags the code out as text, and a file
    chip's menu adds Quick Look for files the opener shows in Quick Look. The
    iOS arm offers Copy, Copy as Markdown and Select Text. One transcript-owned
    sheet presents selectable plain text; transcript text keeps its context menu.
  - The transcript column is at most `ReadableContentWidth.transcript` wide and
    centered in the scroll view; on iOS that width is unbounded.
- **Composer (`ChatComposerView`).**
  - The multi-line field is the `ComposerTextInput` seam: a `UITextView` on iOS
    and an `NSTextView` bridge on the Mac, because the Mac field editor consumes
    ⌘V and marked IME text before SwiftUI can act on them.
  - On iOS, the keyboard and Paste from Clipboard both use `Pasteboard.Content`.
    Choose one representation per item provider. Admit files immediately to
    the draft’s deferred import queue and preserve independent text and links.
    `ComposerDocument` serializes pasted text at the selection and blocks
    submission until the pending loads finish. Retiring it cancels the queue.
    Mac drops and iOS paste share the provider file loader. On Mac,
    `ComposerPaste` gives file URLs precedence over images and text.
    On both platforms, text of `ComposerPastedText.attachmentThreshold` (1,500) or more
    trimmed characters becomes an inline pasted-text chip at the selection;
    shorter text remains ordinary inline text. `ComposerDocument` owns the
    ordered main-actor buffer and all range edits, adopting native TextKit 2
    storage while mounted. Serialize only at persistence and send boundaries.
  - On the Mac, Return sends through `onSend`, steering when a turn is running.
    On iOS only a hardware keyboard's Return sends, through a priority
    `UIKeyCommand`; the on-screen Return key inserts a newline, so a slip
    beside the space bar never sends a half-written message.
  - On the Mac the composer's text view is an ordinary key view, so SwiftUI
    focus tracks it, it is the window's default focus, and Tab and Shift-Tab
    leave it. Paste is enabled whenever the clipboard holds attachable content,
    even with no text. When a printable key or ⌘V arrives while no editable text
    view is first responder, `AppKeyMonitor` moves focus to the key window's
    composer first; the sidebar keeps type-select, a focused web view (visuals,
    diagrams, HTML previews) keeps every key for its own fields, and Space and
    control keys pass through. Switching conversations keeps composer focus.
  - While a turn runs in a thread whose gateway serves its queue and the draft
    is an ordinary message, the send control is an `AppMenu` with a primary action: a tap or Return steers, and
    a long press or the Mac menu indicator offers Steer and Queue. Queue keeps
    the keyboard up and is also a named accessibility action.
    Shift- or Option-Return inserts a newline, and Return never sends while IME
    text is marked. In Mac Quick Entry, Up Arrow in an empty field inserts the conversation's last
    sent prompt for editing (`SentPromptRecall`: nothing when that prompt is
    not loaded or contained only image/file attachments). `ChatMessage.composerContent`
    is the one message-to-composer conversion, and `restorableComposerContent`
    the one rule for a message the composer holds in full. v2 recalls restore
    inline chips; earlier pasted-text attachments expand as plain text.
    Esc stops a stoppable turn through the
    same `stopTurn` path as ⌘. and Stop; otherwise it continues up the responder
    chain.
  - On the Mac, files, folders and images dropped on the transcript or the
    composer attach through the same paths (`composerAttachmentDrop` and the
    text view's own drag handling), and the composer shows an accent outline
    while a drop is over the chat.
  - Pending images and files are uniform tiles
    (`ComposerMetrics.attachmentTileHeight`: 64 points on iOS, 48 on the Mac),
    scaled with Dynamic Type, in one horizontal strip above the field. The
    composer grows by one row however many are added. Each tile has a corner
    remove control with a `ControlMetrics.minimumTarget` hit area, and the whole
    strip is a composer control hit region, so it scrolls.
  - The attachment menu offers, nearest the finger first, Choose from Library,
    Paste from Clipboard, Choose File and Take Photo, so an accidental second
    tap lands on the cheapest item and never opens the camera. It
    is an `AppActionMenu`, so it opens on touch-down instead of on release, and a
    touch that starts on it belongs to the menu: press, slide and release picks
    an item, and a swipe from it does not move the drawer.
  - **Choose File** attaches any file, or a folder as a zip. `UploadStaging`
    copies it locally and `GatewayUploadClient` streams it to the gateway's
    resumable `/uploads/<id>` session. Four files upload at once. An
    interrupted upload waits and continues from the gateway's offset after a
    backoff, a network change or the app becoming active; on iOS,
    `ContinuedUploadProcessing` keeps uploads running in a
    `BGContinuedProcessingTask` after the person leaves the app. The tile shows
    progress, paused, Uploaded, or a failure with Retry, and sending waits
    until every file is on the host. The message then carries
    `AttachedFilesPromptBlock`, the absolute host paths as plain text after the
    typed message, which is the whole provider handoff
    (`docs/system-architecture.md`, *File attachments*).
  - **Share sheet.** `RemoteCoderShareExtension` lists RemoteCoder for any
    shared content. It moves each shared file into a share in the app group's
    `SharedItemsInbox` (Core `Files/`), writes the manifest last and opens
    `remotecoder://chat/share?id=…` through the responder chain's
    `UIApplication`; Apple offers share extensions no supported way to open
    their app. The router delivers `.sharedItems` to the key screen, which
    starts a New Chat in the host's home folder and, once that draft is ready,
    claims the share off the main actor by moving it out of the group, so it
    attaches once and an interrupted hand-off leaves it in the inbox. Files
    enter `FileAttachmentImports` as deferred imports that delete the claimed
    copy after staging; links and text follow `ComposerPastedText`. Generic
    plain text, or text whose provider prefers inline presentation, arrives as
    text; typed text documents such as source files arrive as files. Nothing is
    sent. A new share removes
    unclaimed shares older than `SharedItemsInbox.unclaimedLifetime`.
  - **Take Photo** presents the system camera (`SystemCamera`, a
    `UIImagePickerController`) for the current draft through
    `ComposerPresentations.camera`, one photo per presentation, and only where
    the device has a camera. `ChatScreenModel.attachCameraPhoto` encodes the
    photo as a JPEG off the main actor, saves that file add-only to the camera
    roll and hands it to `FileAttachmentImports`; a failed save is reported and
    never blocks the attachment. Nothing is sent. Agent `take_photo` captures
    stay out of the camera roll.
  - On iOS, settings, input and actions share one glass surface. The
    focused composer keeps its multiline editor above the action row.
    Unfocused, it folds that same editor to one line between the leading
    attachment control and the trailing actions, and
    gently narrows when space permits. `ComposerInputLayout` keeps the leading
    group bottom-left in both arrangements, retaining every control and its touch
    target. Narrow windows and accessibility text sizes keep separate input and
    action rows. Focus and dictation transitions respect Reduce Motion.
  - On Mac, keep one neutral writing surface with the system keyboard focus
    color. The loading prompt and empty editor share a leading baseline and
    height. Only the native editor follows document identity. Settings and
    actions share the row below, wrapping together by available width and
    zoom. Managed work alone never resizes the composer.
  - The maximum width is
    `ReadableContentWidth.composer`: 600 points on iOS, the transcript's readable
    width on the Mac. Action controls
    are native buttons with `ControlMetrics.minimumTarget` targets (44 points on
    iOS, 28 on the Mac) and `ComposerMetrics` glyph sizes. Every icon button has
    an accessibility label and a `tooltip`.
  - Working state is a spinner in the existing send control (static dots with
    Reduce Motion), and typing restores the steering arrow. A separate status
    row appears only when sending is blocked.
  - Drafts in managed active turns use `ComposerSendButton`'s steering state.
    Externally active sessions stay read-only. The history row and composer
    share `ConversationActivityIndicator`.
  - While the visible conversation has a known running turn, Stop appears
    first in the trailing action group, directly after the row's spacer in the
    stacked layout and directly after the input in the inline folded layout.
    Existing controls keep their positions, so a tap meant for them cannot end
    the turn. It interrupts that
    exact turn through `TurnDispatcher` and Core's `TurnStops` and stays
    disabled until the turn leaves the active turns. An activity read
    requested after the gateway acknowledged the Stop that still lists the
    turn enables it again.
  - A failed Stop shows on its own conversation's composer
    (`TurnStops.failure`), in provider-neutral text. It stays silent only when
    the gateway reports `turnNotRunning`; a Stop that could not be saved, a
    pending resume or unreachable agents always show.
  - The mic button dictates into the draft through `VoiceInputController`.
    While recording, the composer becomes a Voice Memos-style scrolling
    waveform, white bars on red. The Voice Mode button presents the full-screen
    voice UI.
    `ComposerWaveformView` consumes the recorder's level batches;
    `ComposerWaveformRenderer` owns the bounded reusable bar layers and Core
    Animation scroll. Do not add a clock, a display-rate timeline or rebuild
    settled bar geometry per sample.
  - Holding the mic button is quick dictation; a tap dictates as before.
    Lifting sends only through the ordinary send path, and only when
    `finishHeldDictation` reports that spoken text reached the draft the
    screen still shows and nothing else sent the composer or started a
    capture meanwhile. A release that cannot send says so: a blocked send, a
    dragged-away finger or a cancelled touch leaves the text in the draft,
    and a send that fails after the release shows "Not sent". A release
    before capture is live continues as ordinary dictation. Nothing moves
    under the finger: the keyboard and the focused or folded layout stay.
    "Sending…" covers the composer's other controls for at most 1.5 seconds;
    a slower transcript keeps sending behind the mic's spinner, so Stop is
    never hidden for the length of a transcription. The hold is the
    composer's own view state, shown only in the conversation that started
    it, and a late result never changes another hold's state. The Mac has no
    hold.
  - Stop and Voice Mode go through `SlideToConfirmButton`. On iOS a tap never
    acts. Touch-down reveals the "Swipe up to …" guide track, the thumb follows
    the finger, and lifting or cancelling the touch collapses it at once; no
    guide outlives the contact. An upward flick from the button confirms, and
    dragging the thumb its full 64-point travel arms it ("Release to …"). Its
    UIKit `UIControl` owns the touch; VoiceOver activation acts directly. The
    Mac arm is a plain button.
  - A compact context-window gauge appears in the upper-right group before
    reasoning and Fast on iOS, and before the trailing Mac controls, when
    the active thread reports typed token usage, for both providers. Ring and
    popover show one quantity, how full the window is, and turn amber at 75 %
    and red at 90 %, as both providers' automatic compaction nears. The popover
    adds used/available tokens and that the agent compacts automatically. It
    reads `last`, because `total` accumulates over the thread's life and
    re-counts cache reads, and would pin the gauge at full after a few turns.
- **Model, reasoning and Fast controls.** The composer always shows the selected
  model, reasoning effort and Fast state.
  - Model opens a native menu. On iOS, reasoning is a gauge that opens the
    screen-level floating slider on tap or hold
    (`UI/Chat/Composer/ReasoningPickerOverlay.swift`,
    `docs/reasoning-picker-motion.md`). The Mac arm of
    `ConversationSettingsControls` shows reasoning as a native menu of
    `ReasoningSelection.choices(among:)` for the visible levels, labelled with
    the gauge and the current level, and has no slider. The Mac model and
    reasoning menus combine their accessibility children before applying the
    control label and current value, keeping one native menu control each.
  - `ModelPickerPreferences` (owned by `ChatWorkspaceModel`, injected into the
    environment) is the one owner of model and effort visibility. It persists
    each change and tells the workspace once. `ReasoningEffortVisibility` holds
    each provider's visible levels. Max and Ultra start hidden, selections
    clamp to the visible range, and the slider and gauge share it.
  - Fast is an icon-only solid bolt aligned with the gauge: muted when off,
    tinted when on, and dimmed and disabled for models without a fast tier,
    which on Claude is every model except Opus. Its accessible value names the
    state. Activation uses the shared rigid-on/
    soft-off haptics and native press feedback, with no glyph swap or bounce.
  - Settings sync silently in the background, so taps never insert an indicator
    or resize the composer. The controls reflow at narrow widths and
    accessibility text sizes.
  - Reasoning is remembered per model. Settings hold a default reasoning level
    for new chats, per-chat model and reasoning restore from session metadata,
    and changes persist immediately for active sessions.
- **Codex model catalog.**
  - Codex models come from the app-server's paginated `model/list`
    (`includeHidden: true`), fetched through the gateway per execution target
    (physical host).
  - `CodexModelCatalogService` persists the last good list as
    `codex-models.json` in that target's storage directory. It refreshes on each
    gateway connection until one refresh succeeds, and on demand from Settings →
    Models in Pickers → Codex or the composer's Retry.
  - Construction leaves an unread cache unknown. `ChatTargetModel` owns its
    asynchronous cache restoration; a storage actor reads, decodes, prepares and
    writes snapshots away from the main actor. Voice Mode and its configuration
    queries await restoration before validating or projecting models. Final
    workspace teardown retires targets, cancelling and joining their work.
  - When a refresh fails, returns no models or never finishes paginating, the
    last good list stays with a visible error. There is no built-in fallback
    list.
  - Settings derives its catalog source from the same new-conversation target
    resolver. With no host it asks for one; with configured hosts and an
    unavailable host it keeps the catalog unavailable.
    A resolved source with an unread catalog remains Not loaded.
  - `CodexModelCatalog` derives each option from the wire model: `displayName`;
    the known `supportedReasoningEfforts`, dropping unknown ones; Fast from a
    `priority` service tier or a `fast` additional speed tier; and text-only from
    `inputModalities`, which blocks image sends.
  - Models advertising `availableAccessPrograms.cyber: ["daybreakBlue", …]`
    automatically request Daybreak Blue on app-started `turn/start` calls.
    Settings shows a Daybreak Blue badge and the composer a small shield.
    This is derived per execution target, never a stored toggle or a model-id
    allowlist. Missing metadata preserves automatic upstream behavior.
  - Rows with `modelProvider`/`modelProviderName` run on a gateway external
    provider. `ModelOption.modelProvider` keeps it, pickers show
    `pickerTitle` (`Model · Provider`), and an existing conversation's picker
    offers only models of its own model provider: the thread's
    `modelProvider` (`ThreadModelProvider`) when known, else the selected
    model's. An external thread selects the model it reports, and
    `TargetModelCatalog.option` resolves ids on that route. New chats send only the
    model; the gateway resolves its provider.
  - `ModelVisibility` stores per-model overrides by id and is read
    through `ModelPickerPreferences`, separately for each provider. New Codex models appear
    unless the host marks them `hidden`, and hidden ones can be opted in.
    Claude Code models use the same visibility policy with all families shown
    by default; Settings → Models in Pickers → Claude Code edits their alias IDs.
    Host-reported external Claude models keep Codex-catalog visibility and are listed on
    that same page. Native Claude rows use alias visibility.
- **Gemini (Antigravity) conversations.**
  `GatewayClient` opts in with `X-RemoteCoder-Agent-Providers: antigravity, antigravity-routes`
  and lists `antigravity/thread/list` only while `daemon/ready` advertises
  `capabilities.antigravity`. Sends use the standard attachment, pin and visual
  context path. Opened turns replay from gateway history as Claude's do.
  History classifies Antigravity IDs in separate requests, and a Gemini job
  with verified ancestry uses the ordinary subagent header and Back action.
  When the host advertises `steersRunningTurns` in its Antigravity status,
  Composer Send steers the matching active turn through `turn/steer`, including
  when the conversation belongs to a job. Gateway-discovered Gemini models use
  the same model visibility policy as other harnesses. The `antigravity/` prefix
  distinguishes them from models routed through Claude Code.
  `AgentProvider.provider(forModelID:)` keeps a saved prefixed id with
  Antigravity before the catalog loads. Each host's Antigravity status
  advertises title regeneration, compaction, whole-chat forks, changes, queue,
  voice and agents when available. `ChatTargetModel` gates these actions from
  that status. Gemini forks at turns and items only on a host with
  `antigravityItemFork`, and has no async questions.
- **Model defaults and restoration.**
  - `NewChatDefaults` owns independent new-chat model and reasoning policies:
    last manually selected (the default) or a fixed choice in Settings.
  - A new chat uses the saved or fixed choice when it is visible. Otherwise it
    uses `NewChatDefaults.initialCodexModelID` (`gpt-6-sol`) when the host
    reports it and it is visible, then the host's `isDefault` model, then the
    first visible one. Claude uses its preferred visible family, then the first
    visible family in catalog order, without switching provider when all are hidden.
    Settings explains any substitution of a hidden or
    unreported preference, and the stored preference stays unchanged.
  - A refresh re-resolves a new chat's resolved default when that model is no
    longer visible or reported. A model chosen in the composer, the voice picker
    or a shortcut stays, even when hidden, until the host stops reporting it or
    Settings hides it.
  - With no list yet, a new Codex chat has no model: the composer says why,
    offers Retry and blocks sending.
  - While the gateway reports the preferred provider unavailable, a new chat
    whose model was not chosen resolves on a working provider
    (`TargetModelCatalog.newChatDefault(for:health:)`); the picker marks broken
    providers' models and the composer shows one warning line
    (`docs/usage-status.md`, *Provider health*).
  - Opening a conversation keeps its model even when it is hidden or missing
    from the list; a missing model keeps only its reported effort.
  - Only explicit composer or voice-picker actions record manual preferences.
    Applying a resolved default, switching a new chat's provider, and
    opening a conversation never change them.
  - `docs/system-architecture.md` has the restoration and synchronization
    ordering.
- Reasoning summaries are always requested as `detailed`. Core omits the summary
  only when its model catalog sets `supports_reasoning_summary_parameter: false`.
  A model absent from that catalog, such as a resumed `gpt-5.3-codex-spark`
  thread, is still sent `summary: detailed`.
- **Claude models.** Native Claude families come from the host's `model/list`
  rows with `agentProvider: claude` and no `modelProvider`, one per family the
  router's accounts offer, passing the bare alias (`mythos`, `opus`) so versions
  follow the router's newest model. Hosts that report none fall back to the
  built-in Fable, Opus, Sonnet and Haiku. Numbered IDs resolve to their family
  alias. Only Opus offers Fast, Claude Code's fast mode, sent as the `fast`
  service tier. While a specific Claude account is selected, pickers show only
  the native families that account lists (`models` in the router inventory,
  `ClaudeRouterAccountState.offeredModels`); account rows mark Cyber
  Verification Program accounts with a shield. New chats follow the configured
  model policy.
- **Providers.** Picking a model picks the provider for a new chat. On a gateway
  advertising `capabilities.conversationSwitching`, an existing chat's provider,
  model, route and actions come from its gateway header
  (`ConversationSwitchHeader`, contract in `docs/model-switching.md`), owned per
  host by `ChatTargetModel.switchDirectory`. Accept a thread's cached header before
  making the chat active, so observation and change review never ask for what it
  rules out.
  Gating a fresh resolve uses the connected client’s negotiated capability,
  independent of when the event pump reaches the main actor. Rows, reads, `conversation/resolve`,
  saves and `conversation/changed` feed it; a lower revision never replaces a
  higher one, and only those authoritative sources replace an equal one, as
  when a turn's execution changes. A switched chat's turn start and completion
  reread it. The thread-id prefix decides only for chats without a header and
  for older gateways; never add a new prefix decision for an existing chat.
  - Header actions gate fork, compaction, voice, queue, changes and rename
    (`ConversationSwitchHeader.allows`): an unlisted action is refused with
    `actionUnavailable`, a listed one on a switched chat is allowed, and an
    unswitched chat leaves it to its harness. The projection computes fork and
    edit points for every thread; `ConversationSwitchDirectory.forksAtTurnBoundaries`
    decides them by the `fork` action for switched chats and the harness otherwise,
    and a host's item-fork flag adds Gemini. Activity, questions, route labels
    and the desktop link read the header too.
  - The picker offers every harness when the header lists `switch`, marks
    choices that hand off with `arrow.triangle.swap`, shows
    `switchDisabledReason` and keeps a running turn's own model and effort as
    "Running on …" beside the next choice. One pick saves through the revisioned
    `conversation/settings/update` form with a request id minted per pick; it
    sends nothing, a lost acknowledgement resends the same request id, a
    conflict adopts the returned header, and header-managed chats write no
    picker metadata and ignore native `thread/settings/updated`. Voice Mode's
    picker offers the same switch for harnesses that support voice. The
    composer says how many automations run in the chat; each follows its model.
  - A switched chat sends through `conversation/input/submit` with the user
    message id as `inputId` and never opens a native session itself. A pending
    claim, or a submit whose acknowledgement was lost, is read again by the same
    id, never resent; `missing`, `inactiveUnknown` and unknown dispositions hold
    the message as uncertain. An `unknown` receipt whose reason is
    `evidenceUnavailable` is uncertain at once, and a `wait` with that reason
    leaves the later message Not sent. Rows show the receipt's optional
    `message`, else a local explanation, never a reason code. The header's
    `inputHold.message` shows above the composer while the gateway holds input;
    the next send rechecks, so there is no retry control. Explicit steering names its exact
    turn and never falls back to a start. `turn.rcSwitch` projects one
    `HarnessSwitchDivider` on that turn, live and from history.
- Deep links: `remotecoder://chat/new` starts a new chat and focuses the
  composer. `remotecoder://chat/voice` opens Voice Mode on the current
  conversation. `remotecoder://chat/voice?fresh=1` first starts a fresh chat with
  app defaults. `remotecoder://chat/call?id=` presents that exact voice call
  while it is live and is otherwise dropped.
- Task-completion notifications are broker-backed; the system's notification
  settings are their only switch, so registration always carries the alert token. The
  iOS and Mac apps register for remote notifications (the Mac through
  `com.apple.developer.aps-environment`, both from `RC_APNS_ENVIRONMENT`),
  register their device with every host
  through `DeviceRegistration` (one per host, fed by `PushTokenSources`, fenced
  by connection generation, failure shown on the host's Settings row). iOS
  shows a small in-app banner when other sessions finish; the Mac shows the
  system banner.
  Foreground presentation uses the scene's single in-app overlay. A refused
  cover dismissal can offer a retry only while active in the same scene epoch;
  inactivity clears it. Warm OS taps whose refused dismissal finishes before
  activation may have no retry banner. That activation-order edge remains a
  physical-device validation gap; there is no second pending-banner queue.
  Notification taps resolve the recorded host and thread, ignoring retired
  enrollment fields, then recheck that owner after loading before committing
  selection or question focus. Explicit navigation supersedes the pending tap.
- On `.inactive` the workspace awaits one fleet Live Activity pass after the
  hosts' scene work, so an activity and its token registration exist before
  suspension. The coordinator gateway authors every later update from
  `daemon/liveActivity/fleet` content, including both providers, and ends it
  once every declared host is current and empty.
- Settings include an appearance theme picker (`AppThemeStore`) for glass,
  message and status tinting.

## Conversation drawer (`UI/Conversations/`)

- Threads marked with the existing `automation` purpose appear in a collapsible
  Automations section between Pinned and Chats/projects, even when settled.
  Pinned automations stay in Pinned; automation rows carry a small clock-arrow
  symbol on both platforms. Membership comes only from the authoritative purpose.
  A scheduled follow-up in a user-created conversation does not change its purpose.
  Automations starts expanded and persists its fold per device, like Pinned. Expanded, it lists its first five rows in
  drawer rank plus the selected row, and a "Show N more" item reveals the rest.
- One drawer lists every gateway's conversations together, addressed by
  `ConversationAddress`, with cwd badges, relative timestamps and
  active/resuming state. Selecting a row selects its host, and rows show the
  host name once several hosts exist. The new-chat control is a menu whose
  primary action targets the selected host and whose items name every
  destination. Errors are attributed per host.
- `ConversationHistoryView` is the one conversation list. `ChatSidebarContainer`
  shows it as a persistent `NavigationSplitView` sidebar at regular width (iPad
  and the Mac) and as the drawer with its pan gesture at compact width.
  `ChatCommands` builds the menu bar from the key window's `ChatWindowActions`,
  which `ChatWindowActionsPublisher` publishes through an equatable view with
  `focusedSceneValue`. `ChatWindowCommandState` holds menu values and enabled
  commands; the identity-compared performer resolves current actions when run.
  Draft edits that leave this state unchanged do not republish the menus.
  `ChatCommand` is the one list of command titles and
  default shortcuts for the menus and the ⌘K `CommandPalette`. The Mac delegate
  owns `ChatKeyboardShortcuts`, the device-local override store; menus and palette
  labels read that same owner. Settings → Keyboard records, clears and restores
  bindings. Left and right sidebars default to ⌘B and ⌥⌘B. Recording is confined
  to its focused native button and bypasses `AppKeyMonitor` while it has focus.
  Plain 1–9 count only visible Chats rows (project rows in Projects mode).
  Plain Up/Down follow every visible conversation row. Drafts are separate.
  `ChatNavigationKeys` routes hardware keys by window. A focused composer
  keeps them whenever its native buffer is nonempty or has marked text.
  Go-menu order comes from
  `ConversationSidebarNavigation` over the sidebar projection, resolved only
  when a command runs. Positions and Previous/Next follow the visible rows;
  ⌘K and Next Needing Attention read the projection with every fold open. Find in Conversation (`TranscriptFind`) matches loaded
  message text with `TranscriptSearch` off the main actor, only when the query
  or transcript identity changes, and jumps with `revealTranscriptRow(_:)`.
- `ConversationHistoryView` owns snapshot observation and the captured layout.
  `DrawerHistory` holds both bindings. Plain keys and positional Go commands
  read the displayed snapshot while open, including held order during interaction,
  and project live rows on demand while closed. The `ConversationHistoryList` seam
  presents it: the iOS arm uses inset dividers between rows and a filled
  selection. Trailing chevrons on section headers fold Pinned, each project,
  Automations and Settled. The
  Mac arm is a `List(selection:)` source list with a Pinned
  `Section(isExpanded:)`, an Automations `Section(isExpanded:)`, a Chats
  `Section` below them, and, in Projects, one `Section(isExpanded:)` per
  project, then a Settled `Section(isExpanded:)`
  whose selected row stays visible below it while folded. Below Search sit
  Priority/Projects, Unread Only and View Options for bulk commands.
  The bottom bar holds usage rings, status messages and settle undo.
  - A Mac row keeps one height: a reserved leading unread dot, the title and a
    compact date (projected through `ConversationSidebarDateCache`, keyed by
    date and current day, bounded to 2,048 labels),
    then the provider mark, the folder name, the bare host name once several
    hosts are configured, and a symbol-sized status (questions, working, needs
    input, unknown, probably done). Hover and loading reuse the date slot.
  - The Mac list keeps only batch selections locally. Its single selection and
    keyboard origin follow `ChatWindowModel.navigationAddress` through deferred
    commits and uncached header reads. A click focuses the destination after its
    composer document arrives unless superseded. Arrow keys keep list focus. Rows draw
    their question count themselves: on macOS 27 a `.badge` on a `List` row
    makes that row ignore clicks and its context menu. The selection context
    menu's primary action, Return or double-click, focuses the composer. ⌫ settles the selected rows
    that are not running, with Undo, or unsettles them when every selected row is
    settled. Hovering a row that can be settled replaces its date with a
    checkmark button that settles it.
  - The sidebar search field (`.searchable`, sidebar placement) binds
    `ConversationSearchSession.query`; see conversation search below.
    `ConversationSidebarSections` regroups the flat items into `Section`s.
  - Selecting several rows gives the context menu batch Mark as Read and
    Settle N Chats, or Unsettle N Chats when every selected row is settled;
    only a single selection opens a conversation.
  - The visible Mac sidebar ranks observed snapshots live, including when
    non-key. Retain read rows only for the current Unread Only visit. Hold
    order during scroll, menu tracking and brief pointer or key navigation, while
    refreshing row content. Pointer rest never freezes the list. Keep structural
    moves unanimated on macOS 27. The split view owns show and hide motion,
    and toggling the Mac sidebar leaves the composer’s focus alone.
- While a finger drags the drawer, only two layers move. The `swipe` journey
  checks it on the test iPhone before each release: from 4.88.0 to 4.91.0 the
  drawer stood still for 25 to 40 ms as a drag began
  ([#2079](https://github.com/emileberhard/tracker/issues/2079)).
  - The journey puts the list out of date before each opening swipe, because an
    unchanged list hides the cost of applying one.
  - A drag's start calls only `leaveClosed`. The sidebar's safe areas, the
    keyboard and the list's live observation wait for `isOpen` after the release.
  - `DrawerViewController` moves the panels' layers, never the views' `transform`.
    UIKit tells every hosting view below a view whose `transform` changes, and each
    transcript row is one: they took 16 ms in the first frame of a drag and about
    4 ms in every later one. `report` tells them once, when the drawer rests, so
    frames in global coordinates are right at rest and lag during motion.
- The drawer stays mounted while closed, so every chat model change would
  otherwise rerun its projection over the whole history.
  `ConversationHistoryView` reads `ChatWorkspaceModel.sidebarSnapshot(arrangedBy:in:)`
  when its open, visible observation task starts and then through that task’s
  `Observations` loop. A closed or occluded drawer keeps its last snapshot and
  invalidates its captured layout; returning reads current state before awaiting
  observed changes. Its `body` reads live sidebar state
  only while open with no snapshot yet. Restoring a host's chats prepares one
  again, so the first drag after launch has its rows. Apart from the sort, the
  projection stays linear in the row count. It builds a row only for a chat that is shown and formats each
  per-host working directory once per path.
  It emits one flat list with the Pinned, Automations, Chats, project and Settled headers and
  "Show N more" items as items, so a row keeps its `ForEach` identity when a pin moves it
  between sections and slides instead of crossfading; only the Mac arm
  regroups the items into `Section`s.
- Unsent drafts sit outside that item list in `ConversationSidebarSnapshot.drafts`,
  so they never take a rank, join ⌘K or move rows. A Drafts section leads the
  drawer, newest first, three until "Show N more" reveals the rest,
  and labels the rows below it Chats. A draft row opens on tap through
  `ChatWorkspaceModel.openUnsentDraft`, which commits on its own main-actor turn
  like `switchConversation`. Discard is a trailing swipe and an accessibility
  action on iOS and a context menu on the Mac; it shares the drawer's undo bar.
  Mac draft rows are plain buttons outside the `List` selection, and iOS draft
  rows have no lifted row menu.
- Conversation search has one owner per window, `ChatWindowModel.search`.
  Preparation, result mapping and merging run off the main actor. Generations
  fence both keyword and meaning replies. The shared host information reader
  supplies routing and verified gateway identities. Send one request per tier
  to each distinct enrolled owner and combine independent catalogs in configured
  order. Cached titles appear before the keyword tier settles, and meaning appears
  after it. Deduplicate across sections against their fixed previews so expansion
  cannot displace another section's results. A hidden drawer suspends search
  without publishing into its retained list. Reopening restarts interrupted work
  or a visible query whose routing changed. The drawer reads `isActive`, and only
  its search results view reads the result snapshot. ⇧⌘F focuses the Mac sidebar
  field through `ChatCommand`. Message hits and item links use the screen's
  resume task, history window and transcript scroll request. A highlight changes
  the inputs of its target row and adds no row observation.
  The iOS drawer's search field sits in the bottom `safeAreaBar`, and the drawer
  hides the bottom scroll edge effect. The bar extends that blurred edge under
  the field, which costs about four offscreen passes per frame whenever the
  drawer is on screen (`DrawerMovement` on the test iPhone: 32.9 without it,
  37.2 with the automatic or the hard style). `DrawerBottomBarBackground`
  draws a plain gradient above the bar in the drawer background color, which
  measures the same as no fade. Its solid area keeps rows from showing through
  the shared `AppGlass` search capsule. Keep the system effect hidden unless
  a device trace shows the pass count unchanged.
  [System architecture](../docs/system-architecture.md#conversation-search)
  owns the search, locate and Ask contracts.
- Opening the iOS drawer captures a `ConversationDrawerLayout` with every row's
  `ConversationDrawerRank`. Captured rows keep it until the next opening, so a
  completing turn or a changing badge never moves a row under the finger.
  New rows keep their first admitted rank. Order changes wait while scrolling, swiping or
  showing a row menu; content changes apply immediately. Snapshot assignment
  owns the smooth reorder animation and rising rows draw above their neighbours.
  Pinning or unpinning changes order through the same assignment, and so does
  any change to a row's settlement mark, from this app, another device or an
  agent, and any settle, unsettle or undo here, which bumps
  `ConversationList.settlementEdits`: the projection replaces that row's
  captured rank. Settlement from activity or the three-day automatic settle
  waits for the next capture.
  See *Conversation drawer order* in `docs/system-architecture.md`.
- The View Options button (`ConversationDrawerFilterButton`) opens a popover,
  not a sheet, with the Priority and Projects views, Unread Only, Select, Mark
  All as Read and Collapse All and Expand All. The Mac's View
  menu and command palette offer Collapse All Sections and Expand All Sections
  as separate stateless commands, so publishing window actions never computes
  the projection. Settle Conversation likewise reads only its own
  conversation's state through `ChatWorkspaceModel.settlement(of:)`.
  The view, filter,
  folded projects and the Pinned, Automations and Settled folds are device preferences in
  `ConversationDrawerPreferences`; Collapse/Expand All includes the displayed
  Pinned, Automations and Settled folds, and the present projects only in
  Projects mode. Pinning a chat unfolds Pinned;
  revealed "Show N more" sections, revealed Automations rows and the Settled
  row limit belong to the window and reset between openings: when the drawer
  opens and when it comes to rest closed.
- Probably done is a gateway suggestion in the marks replica, queried by
  `ConversationMarks.isProbablyDone`: no purpose or pin and activity at or before
  `doneThrough`. It is a badge only and never changes the row's rank. Its green
  outline checkmark updates immediately on both platforms, except on live rows
  or the Settled shelf. Unsettle clears it.
- Conversation marks have one owner per target: `ConversationList` holds a
  `ConversationMarksReplica`, applies changes optimistically, persists them
  with `ConversationMarksStore` and sends them in order through
  `ConversationMarksRemote`. `ChatTargetModel` reads the gateway's marks on
  every connection (`marksSync`) and applies `conversation/marks/changed`
  deltas. Native `thread/archived` drops the thread's header like a deletion
  and `thread/unarchived` refreshes the list; the app has no Archive. Never
  keep a second copy of pins, read state or settlement beside it. Settle and
  Unsettle are offered only once the target's acknowledged marks document has
  `schemaVersion >= 2`, because an older gateway rejects the whole pending
  batch. Workspace actions (`markRead`, `settle`) act on the conversation's own
  address.
- Standard refreshes fetch the latest 30 conversations and merge them into the
  persisted cache instead of replacing it, so older known conversations stay
  listed. Pull-to-refresh (iOS) requests up to 200 through cursor pagination, then
  merges and persists them.
- Rows have a context menu to pin, rename, unpin, regenerate a row's
  name through `conversation/title/regenerate`, mark as read or unread, mute or
  unmute (marks schema 6; a muted row shows `bell.slash`), fork, settle (not
  while it is running) or unsettle, and copy a reference. On iOS a
  leading swipe toggles read state and a trailing swipe settles or unsettles.
  A settle from the drawer or sidebar offers Undo for five seconds, which
  restores the prior pin and unread state. Settle Conversation (⇧⌘S, in the
  Mac's Conversation menu and the ⌘K palette) settles or unsettles the open
  conversation; it uses the captured settlement only while the drawer or
  sidebar is visible, and running it again is its undo.
  A Codex thread in the host's default context copies ChatGPT Desktop's
  `codex://threads/<id>` link, which that Mac's desktop app opens (upstream
  `/app` builds the same form). Claude threads copy the exact gateway thread ID. Neither names the host.
  - A row with a known `forkedFromId` shows a branch symbol beside its other
    status icons. "Open Parent Chat" switches to that immediate fork
    source on the same host, including when its header is not cached.
  - On iOS, `ScrollItemContextMenu<ConversationAddress>` resolves the pressed
    row on the list's scroll view, excluding the floating header and bottom
    bars via `ScrollItemMenuObstruction`. Keep its native interaction for
    secondary clicks. The native lift uses a clipped snapshot and hides the
    source until dismissal. SwiftUI `.contextMenu` can rebuild between
    touch-down and lift-off and drop the tap.
  - On direct touch, `DrawerRowPress` checks the same row at the 280 ms hold
    and opens its actions through a native menu button at the press point.
    UIKit owns highlighting, haptics and slide selection from there. Keep
    the list order stable while either menu is open. The row's accessibility
    actions expose the same commands.
- With marks schema 5, pins are flags and titles come from the provider thread's
  `name`, then its `preview`; Rename uses `thread/name/set`, and Regenerate Name
  is available on pinned and unpinned rows. `thread/name/updated` retitles the
  cached row on its own host, so producers such as automations name their threads
  through `thread/name/set` instead of teaching the app their prompt format.
  Below schema 5 the pin name remains the title,
  Rename edits that name, and Regenerate Name is available only when unpinned.
- Tapping the visible chat or dragging left closes the drawer. The dismissal
  surface dims the shifted chat while the drawer keeps its normal colors.
- `ConversationDrawer` (`Platform/iOS/`) is a gesture-owned UIKit container, not
  a scroll view.
  - One pan recognizer on the container owns horizontal
    drags. Vertical-only scroll views wait for it to fail, and it waits for
    horizontally scrollable descendants. The first gesture therefore opens or
    closes the drawer even during transcript momentum, and the panel scrolls on
    its first touch, including during the settle.
  - `DrawerMotion` owns progress: 1:1 drag, a velocity-carrying spring on
    release, and `isOpen` requests from the current position. The render server
    draws each spring, so a slide survives a busy main thread once committed.
    Never move a panel per frame from the app.
  - A control opens or closes the drawer with `DrawerPresentation.move(open:)`.
    It only starts the slide, so the first moved frame waits for nothing else;
    the next main-actor turn hands the slide to the render server
    (`handOffMotion()`) and sets `isOpen`, so everything that reacts to it runs
    once, behind a slide that is already moving. Setting `isOpen` in the tap
    delays the slide by all of that work.
  - `DrawerPresentation` owns the open state: `isOpen` flips once the slide of a
    release or a request is under way, and `isSettledOpen` and `isSettledClosed`
    follow the motion's resting state as stored flags, so each notifies only when
    it changes. The window owns it. Views read it through `HistoryCover`, and
    only in the leaf that needs it (`HistoryCoverEffects`, the history list, the
    file and directory presenters). `ChatScreen`'s body reads none of it, so
    opening, closing or resting never runs that body. Only the container, the
    `DrawerOpenChange` modifier and the history list react to `isOpen`.
    `ConversationHistoryView` prepares its rows once each time the drawer comes
    to rest closed, again when a host's chats have been restored, and once in a
    drag that is still held after 120 ms, each one snapshot without live
    observation. Applying a changed list takes 15 to 30 ms, so a swipe never does
    it: nearly every opening swipe ends within 100 ms. Its rank, its current
    rows and live observation start with `isOpen`, one main-actor turn behind the
    slide.
    It animates its surface only once the drawer rests open. Then
    `HistoryCoverEffects` covers the chat (its `SurfaceVisibility` and composer
    block) and marks the window's drawer open for refresh, warming and the
    transcript-cover
    policy. Closing uncovers it at once. Only the transcript's idle reveal task
    observes the overlay's settled-closed flag to pause older rows during motion
    and coverage. Its initial tail always mounts. Keep gesture-begin work to motion
    and haptics: anything added there delays the first moved frame.
  - Both panels move in whole device pixels (`translation`). A sub-pixel
    offset re-rounds UIKit-backed descendants by a pixel per frame, which
    re-wraps or truncates text that fits within a pixel during the slide.
  - Never wrap the transcript or history list in another scroll view to animate
    the drawer. A moving UIKit scroll view captures the next touch and swallows
    the gesture.
- The header floats over the list in a `safeAreaBar` with a soft top scroll edge
  effect and the chat header's 44-point glass controls: Settings, View Options,
  the usage capsule and New Conversation (Done while selecting). Selection
  replaces the bottom status area with a Mark as Read and Settle bar, which
  offers Unsettle when every selected row is settled.
- Claude, Codex and Gemini usage rings in `UI/Accounts/UsageDetailsView.swift`
  share a glass capsule and `UsageRingButtonShell`. Each shows its selected
  subscription's logo and remaining weekly allowance; the inner 5-hour arc
  appears only while on pace to run out. The Gemini ring is hidden while no
  connected host reports a quota, and only it and Accounts request a Gemini
  quota read. In the iOS drawer header the capsule takes the width the other
  controls leave and draws the largest ring size that fits
  (`UsageRingsControl`), hiding when none does; fixed ring sizes there pushed
  the header past the 305-point drawer of a 402-point iPhone.
  - When a router is configured, Claude subscriptions come from llm-router, deduplicated by router account ID
    across hosts. The newest successful router list is authoritative wholesale.
    Within a refresh, a gateway that reports route options takes precedence over
    one that omits them. The app owns quota staleness. Opening uses automatic reads. Use one scoped inventory refresh for all managed Codex logins on a ring tap
    and the combined scope for Accounts. Match by verified workspace. Keep host
    bindings for reset actions and standalone usage. Selection publishes only after
    router confirmation and never changes a conversation's host-default target.
    Failover's active account is distinct from the selected preference.
  - Native Claude uses its CLI login; router mode delegates account creation,
    removal, sign-in and reconnect to llm-router. Without a router, its
    account-management and speech features remain unavailable.
    Codex usage follows the selected host default. Missing usage stays unknown.
    A provider the selected host's gateway reports broken dims its logo and
    adds a warning badge; its popover states the reason. Unreported health
    shows nothing.
  - `AccountDirectory` owns Codex reset redemption; `RouterAccountDirectory`
    owns Claude redemption. Their `AccountResetRedemptions` persists one pending
    attempt per subscription before submission. Retry retains its offer, key and
    host-default gateway account ID across restarts; keys serialize as lowercase
    UUID strings. `ResetRedemptionFailover` submits through connected gateways
    first, then the attempt's host, moving on with the same key only when that
    gateway submitted nothing or left the outcome unconfirmed
    (`ResetSubmissionCertainty`); a later refusal never downgrades an unconfirmed
    result. `AccountResetRedemptions.resume` admits unconfirmed attempts younger
    than ten minutes from uncancelled foreground refreshes within the owner's
    revision; unknown gateway responses count as unconfirmed.
    A definitely refused retry keeps Retry and adds Forget.
    Missing accounts and host changes only cancel work, preserving same-key
    Retry. Forget preserves the unknown outcome in copy. Claude reset
    freshness uses the reset observation, separately from inference usage.
    Pending work holds `BackgroundExecution` through scene backgrounding; only
    termination, execution expiry or its own host retirement cancels it. Other
    hosts' changes and Claude preference selection never cancel redemption.
  - See `docs/usage-status.md` and `docs/provider-accounts.md`.

## Other screens and shared UI

- **Directory picker (`UI/DirectoryPicker/`).**
  - It browses the remote home tree. `HostDirectories` reads the home path
    once per connection from the gateway's `host/info` and keeps its immediate
    children warm. Its timer refreshes only while one of the host's models is
    visible. A read superseded by a reconnect retries on the new connection.
  - `HostDirectories.lastKnownHomePath` is the one home path every view and
    working-directory default reads (`ChatTargetModel.remoteHomePath`). It
    persists per host, so paths show relative to home at launch and while the
    host is offline; never keep another copy of it.
  - The host's gateway owns its favorites. `HostDirectories` keeps a replica:
    the last acknowledged list plus pending add and remove changes, cached in
    defaults, so favorites show before connecting and a change made offline
    is sent on the next connection. Every target of the host shares that
    replica, reads the list over the host connection whenever it connects and
    applies `directory/favorites/changed`. Hidden targets run no event pump,
    so the app becoming active and the picker opening also reread every
    host's list. Only `-32602` drops a sent batch (the replica admits only
    paths the gateway accepts); any other failure keeps it for the next of
    those triggers or an edit, with no timed retry.
  - Favorites form a compact two-column grid, one column at large text sizes,
    and stay in the tree so their children remain browsable. The grid lists
    every host's favorites (`ChatWorkspaceModel.favoriteFolders`), each named
    with its host when more than one is configured; choosing another host's
    favorite switches to that host (`selectFavorite`). Tree rows are
    compact with separate disclosure controls.
  - On iOS, the picker owns one `ScrollItemContextMenu<DirectoryMenuID>`,
    sharing the drawer's UIKit interaction. Cell anchors resolve the exact press;
    never attach SwiftUI `.contextMenu` to cells inside the grid's single List row.
    Favorite and Browse presentation IDs stay distinct even for the same host/path.
    Preview and actions are captured together at opening; accessibility exposes
    the same actions. Mac keeps native SwiftUI menus through the platform seam.
  - The chat picker's host switcher is backed by `ChatWorkspaceModel.select`,
    and each folder tree and its selection callback stay bound to one host
    model. The voice picker stays bound to its call owner.
  - The header uses `DirectoryQuickSwitchPresentation`: tap opens the picker,
    and hold, slide and release previews then selects a favorite on any host.
    `TapHoldButton` owns the continuous touch and captures the source frame
    when its hold begins; UIKit movement tolerance cancels a displaced contact
    before recognition. Header controls apply one shared press response; see
    `docs/directory-quick-switch.md`. The Mac `TapHoldButton` is a plain click
    with no hold.
- **Glass.** `UI/DesignSystem/AppGlass.swift` is the only Liquid Glass entry point.
  - `.appGlass(in:, interactive:)` gives app-owned floating controls and
    banners the same Regular glass, theme tint and hairline on both platforms.
    An active drawer filter uses an accent badge over the shared glass.
  - Drawer rows use inset dividers between adjacent items and a fill for
    selection. The drawer background is black in dark mode and lightly tinted
    in light mode. Host labels use a muted accent.
    `.appContentSurface` fills persistent chips and cells, and
    `.themedSurface` fills transcript content. The user-message bubble uses
    the same `AppTheme.surfaceTint` color and opacity as glass, drawn as a
    regular shape fill.
  - `scripts/lint-glass` rejects raw `.glassEffect(` and
    `.buttonStyle(.glass/.glassProminent)`.
  - Reuse `GlassToolbarControl` for toolbar and menu capsules.
- **Settings.** Each platform's `SettingsChrome` defines `SettingsView`; the
  pages and sections it composes are shared in `UI/Settings` and use
  `SettingsPage`, which never adds its own `NavigationStack`. On iOS it is a
  sheet from the chat screen with the default system presentation and a close
  button, and no matched zoom source or custom animation. One `NavigationStack`
  root lists Hosts (with Cluster), Accounts & Usage and Automations, the chat
  defaults, Models in Pickers (one page per provider for models and reasoning
  levels), Voice & Dictation, Live Location (only with a Maps key) and About
  (version, log export, licenses). On the Mac it exists only as the `Settings`
  scene (⌘,): General, Keyboard (with quick entry), Accounts, Hosts,
  Automations and Dictation panes, the last pane restored from
  `settings.selectedPane`, and no in-window settings sheet; the usage ring's
  All Accounts opens its Accounts pane. Settings holds no haptic or
  notification switches; the system settings own those.
- **Platform metrics.** Shared views take sizes from `ControlMetrics` (minimum
  hit target, row insets), `TypeMetrics` (fixed symbol sizes, scaled to the
  Mac's 13-point body, and the code font) and `ReadableContentWidth` instead of
  literal 44-point frames and fixed font sizes. Icon-only buttons add
  `.tooltip(_:)`, a Mac tooltip that does nothing on iOS. Do not use `.help` in
  shared views: on iOS it sets the accessibility hint.
- **Haptics.** `docs/haptics.md` owns the tactile vocabulary, press/preview
  behavior, audio policy, tuning and verification. All app feedback goes through `HapticService` and the
  `HapticEvent` / `StreamingHapticRecipe` catalogs; do not add raw generators
  or per-screen pattern constants. Semantic events submit synchronously through
  the service's window-attached native pool, shared with gesture players. Root
  attachment teardown is identity-fenced and removes retained UIInteractions;
  never add an observable pulse, sensory-feedback hop or keep-warm timer.
  Native contact callbacks play before gesture accent preparation; SwiftUI
  buttons dispatch directly from their native isPressed transition.
  Streaming word marks belong to
  `RenderedMessageStore`, driven by the existing reveal-cover ticks through a
  stateless handle. `HapticService` owns global cadence and a separate streaming
  player. Ineligible frames discard pending marks; no replay, extra clock or
  per-frame observation is allowed. New native menus use `AppMenu`, or `AppActionMenu` for a plain
  action list that opens on touch-down. Preserve native menus and the
  reasoning gesture bridge when adding control coverage. `scripts/lint-haptics`
  enforces these boundaries.

## Voice Mode (`Services/RealtimeVoice/`, `UI/Chat/VoiceMode/`)

The gateway side is in `host-daemon-rs/AGENTS.md`; both paths are in
`docs/system-architecture.md`, *Voice paths*.

- `VoiceModeView` is a neutral call surface. It shows the model, reasoning and
  Fast state, plus a compact status and labelled Mute, Speaker and red
  End call controls. Chat minimizes without hanging up, and Transcript opens the
  available call transcript in a sheet. Selected controls reflect
  call-confirmed mute and route state, and connection failures offer
  Try Again. `VoiceModeComponents` add reconnect, voice selection, the
  continuous transcript and animated speaking/listening state.
- Voice Mode opens an outgoing LiveCommunicationKit conversation automatically.
  There is no push-to-talk, local VAD, local transcription or synthesized reply
  path. Dismissing the full-screen surface does not end the call; Lock Screen
  and Dynamic Island controls stay authoritative in the background.
- `VoiceCallCenter` (app-owned) holds the one call, addressed by
  `ConversationAddress`. `VoiceCall` owns the WebRTC peer connection,
  `CallSystemBridge` the iOS 27 `ConversationManager` and
  `CallAudioRoute` the audio route (`Platform/iOS/SystemCalls/`).
  LiveCommunicationKit is the only call lifecycle: system and in-app mute and end flow through the same conversation
  actions, and WebRTC audio starts only after the system activates the call
  audio session. `CallAudioRoute` plays a short cue on that route when the
  call first connects, before the greeting. `VoiceCall` plays the end cue for a
  connected call before releasing system audio or fulfilling its end action.
  Any playback failure is logged and leaves the call lifecycle moving.
- The system call UI shows the conversation's title (`VoiceCallHost.voiceCallTitle`:
  the pinned name, else the header's title), or RemoteCoder when it has none.
  iOS ignores a `StartConversationAction` handle's display name, so
  `CallSystemBridge.reportDisplayName` reports it as a `conversationUpdated`
  member once the start is fulfilled, again when the thread is known, and after
  each finished utterance when the title changed. The handle value
  `remotecoder-voice` stays fixed. `CallIconMask` is the template icon of the
  in-call screen's button back to the app.
- `CallSystemBridge` creates its `ConversationManager` lazily and replaces it
  before every new outgoing or incoming conversation while no conversation is
  live or being created, and ignores every callback from a replaced manager,
  including its audio activation. An activation already forwarded to
  `RTCAudioSession` is balanced exactly once, on its own deactivation or just
  before replacement, so WebRTC's activation count stays even when a quick
  retry outruns the old deactivation. When media services
  restart while the app is suspended, callservicesd can keep a stale audio
  session ID for the app and never activate call audio again in that process
  (Apple DTS, FB23709940). LiveCommunicationKit never re-sends its
  provider configuration, and iOS 27's own stale-ID check compares only the
  app's unchanged ID, so a new manager is the only public way to refresh it.
  Do not return to one app-lifetime manager, and never activate the audio
  session from the app. A fulfilled start or join that gets no `didActivate`
  within 5 s (normally under 1 s) fails visibly instead of leaving a silent call.
- The WebRTC audio session uses `.playAndRecord` with `.voiceChat`, HFP, system
  input routing, echo cancellation, gain control and noise suppression. Unlike
  dictation, Voice Mode never pins the built-in microphone, so AirPods and
  Bluetooth follow system call behavior.
- The app sends only SDP and control metadata through the gateway. Audio flows
  directly between WebRTC and GPT Live. Transcripts and handoffs arrive from the gateway. The call's `@concurrent`
  pump drops every other method and decodes realtime payloads off the main
  actor, which receives only decoded voice events, in order.
- Realtime audio is a replaceable transport over the canonical agent thread.
  Minimizing keeps the `RTCPeerConnection` alive. A hosted call cannot be
  reattached once it ends, so the app resumes the same logical session by
  reusing its stable `realtimeSessionId` and starting a new WebRTC call with
  reconstructed context.
- Reconstructed context merges dated canonical chat messages with voice-only
  transcript entries persisted in the host's `realtime-voice-history.json`
  (`RealtimeVoiceHistoryStore`). Its writes coalesce for up to 5 s and flush at
  call teardown, backgrounding and host retirement; an undecodable file is set
  aside, never overwritten. Reconstruction sends up to 128 recent role-bearing items within
  8,192 estimated tokens. The gateway budgets history alongside Live instructions
  and owns transcript-tail delivery. Keep transcript notifications attached
  until `voice/session/stop` is accepted.
- Entering Voice Mode in an existing chat resumes that same agent session. A
  fresh chat creates one provisional agent thread, and a failed fresh attempt
  removes only that provisional row. Do not reintroduce an allow-list of
  "voice threads": it once made resumed calls silently create unrelated
  sessions.
- The composer voice button preserves the current conversation. Only entry
  points that set `startsFreshVoiceChat` start a fresh chat: the Voice Mode App
  Intent. A resumed call whose chat has no loaded messages reads the thread's
  canonical tail before starting, the same read reconnect uses; an empty
  screen is unknown, not empty, so it never starts GPT Live on that alone. Only
  a tail read that finds no messages starts without chat context, which a
  fresh call hung up before anyone spoke leaves behind, and a failed read
  fails the call visibly. `just voice-probe-resume-context` compiles the iOS history
  builder into the headless WebRTC probe and verifies remembered context in
  returned speech.
- A displaced call receives `voice/session/preempted` and shuts down
  locally without retrying.
- An agent-ended call (`voice/session/agentEnded`, sent for `end_voice_call` and
  the gateway's farewell close) ends the system conversation
  as `.remoteEnded` and is never auto-reconnected. The call matches the
  gateway's stable error text `voice call already ended by the agent`. A
  reconnect there once resurrected a call the model had just hung up.
- `thread/realtime/error` with `terminal: false` records a diagnostic and leaves
  the call open without retrying output. Missing `terminal` remains terminal.
  `RealtimeVoiceTranscriptState` seals an open generated assistant partial once and
  clears its live caption while preserving caller text. `VoiceCall` returns to
  listening with the same call identity. After that interruption, assistant
  Done seals only accumulated delta text; its uncorrelated final text never
  imports or replaces content. Done without a partial has no text effect.
  This policy survives new deltas, finals, errors and same-provider recovery.
  An error without open assistant output neither activates nor clears this policy.
  A delayed Done may split display segments; these segments identify neither
  provider turns nor playback. Final-only assistant text and revisions are
  unsupported after activation until a fresh provider session.
  The first matching SDP receipt for each native connection resets this policy,
  seals any old assistant partial and preserves historical entries and caller
  text. The gateway starts a new provider WebRTC session for that connection;
  Core emits its SDP after provider creation and before transcript fanout. A
  local start attempt, its RPC acknowledgement and ICE recovery do not reset it.
  The existing resume-history policy still collapses consecutive equal role/text
  entries independently of the local transcript's distinct display segments.
  `thread/realtime/closed` retains its provider reason: only legacy
  `transport_closed` automatically reconnects. `providerClosed: true` is
  authoritative even when its reason equals a reserved legacy string such as
  `transport_closed` or `requested`; an omitted flag preserves legacy behavior.
  Provider termination and unknown or missing reasons end the call without
  reconstructing context. Local `requested` stops and provider `close_requested`
  or `remote_hangup` close normally; expiry, safety, lost and unknown closure fail.
  The gateway independently fences the exact logical session against automatic
  reclaim, protecting older clients too; a new explicit user start remains valid.

## Speech output and dictation (`Services/Speech/`, `Services/Transcription/`)

- Browser dictation's opted-in Mac host owns the native batch pipeline and its
  settings. Its role keeps liveness and reconnect running in the background,
  separately from gateway work loops. Host frames bypass the notification hub;
  admission requires the enabled role and the connection's last sent serving
  declaration. Declaration retries are bounded and never delay chat or role drain.
  The role drains admitted work through result acknowledgement before releasing
  its connection and process activity.
  See `docs/browser-dictation.md`.

- `DictationVoiceProfiles` is workspace-owned and shared by every host's
  controller, independent of the optional library. Only the explicit Voices
  choice and forget timestamp sync; the device-local template never leaves its
  app directory or enters backup. Derive the default from the resolved capture
  model in `TranscriptionSettings.defaultVoices`: Azure uses Only Mine; other
  models use Everyone until explicitly changed. Do not load or create the
  profile under Everyone, except to apply an actual synced forget date: its
  creation time bounds the first history replay. Availability is scoped to the
  selected gateway; without a selected gateway the settings show profile state.
  SpeechKit owns the rolling voice majority. Use its profile readiness for both
  filtering and status.
  History replay runs at utility priority, pauses for energy conservation and
  retries on foreground. The workspace owns effective Voices and replay admission.
- Only Mine feeds the shared `VoiceCheck` with 16 kHz PCM16 from the capture
  sink. The check hands its admitted audio to
  the label request.
  Azure labels use the direct router with FLAC. Failure, an untrusted profile or
  no rejected label preserves the selected provider's transcript. Retain everyone's
  text and carry actual model provenance through
  `DictationTranscript`. Use existing library result kinds and parent IDs.
  `SharedDictationLibrary.resultVersions` alone assigns `delivery`: the
  composer's text is `.selected`, Only Mine's raw parent `.unfiltered`, written
  after its child in one ordered write, failures carry none, and RemoteCoder
  never writes `.retranscription`. Selection follows voice filtering and the
  cancellation check.
  My Voice shows Unavailable only after a missing/refused Azure route; a slow
  check or learning error keeps profile status and reports its own failure.
  The composer document owns persisted restore ranges; edits outside move them,
  edits replacing their text remove them, and sending clears them. Pressing
  Send accepts the text, including failed sends; native undo/redo do not carry
  restoration data. Restore Everyone returns raw selected-provider text. Saved
  recovery recordings keep everyone's text because
  they have no live watcher evidence. Voice Mode bypasses this path.

- `GatewaySpeechAccess` is the app's only dictation-credential path. The
  authorized, uncached `GET /dictation` supplies `{origin, key}` from the host's
  separate dictation-only key file. `GatewayDictationCredentials` stores the pair
  per host in the device-only Keychain, bound to that gateway connection, and
  coalesces credential fetches. Cached access works without the gateway or
  Tailscale. A router HTTP/WebSocket 401 refetches once; saved uploads retry once
  with the replacement key. Other errors do not trigger credential refresh.
  Every supported provider uses SpeechKit `.router`; no provider credential or
  gateway inference key enters the app. The legacy `speechAvailable` capability
  describes the gateway relay and does not gate native dictation.
- **Shared library participation.** The workspace owns `SharedDictationLibrary`;
  participation follows the account's shared profile, with no device setting.
  `prepare` plans only through `makePlan`: a ready profile, cached before
  verification, freezes a shared chat plan whose `archiveEnabled` decides
  archiving, and any `makePlan` error, including an absent profile, means no
  library for that dictation. RemoteCoder never creates a profile or an unverified
  plan. A capture awaiting verification is pending work for its account, never
  held. The library journals original microphone buffers before provider resampling. Connected model/language controls edit the shared profile; composer UI contains no library status. The workspace owns and drains utility-priority original sealing and user-initiated result writes independently of each other and of stop-to-text delivery, which checks the account through the store's synchronous session snapshot and never waits on the store actor. Failed result writes stay queued for the next publication pass and keep their status visible. The shared
  library holds one `BackgroundExecution` before sealing, result archiving or
  requested publication starts and releases it only when all are idle. Expiration
  cancels publication; scene backgrounding keeps it running. RemoteCoder requests
  one pass at launch and one after each finished capture or result, plus one on activation after
  background expiry cancelled or refused a pass; SpeechKit
  retries failed passes itself, so the host has no retry timer, loop or control.
  Foreground activation refreshes the profile explicitly, and a requested pass
  refreshes only if no account session exists; SpeechKit owns interrupted-capture
  recovery. `publicationOutcomes()` is the only publication log: each outcome that
  failed, reported capture failures or changed the held count or recent-sharing
  failure emits one
  `AppLogger` notice with trigger, background state, duration, pending and held
  counts, outcome, error, next attempt, recent-sharing failure and at most three capture
  UUID/case/domain/code failures. Automatic outcomes also update the status.
  Empty capture finalization logs a notice without changing the status line.
  The shared capture and provider recovery recording use one UUID but separate lifetimes:
  draft receipts never authorize archival deletion. Unowned held captures, from
  earlier builds or recorded before a different account was verified, stay held
  until the explicit assignment; recovery of a known other-account capture is
  fenced. The 512 MiB spool
  never evicts unpublished originals. On iOS the containing app alone publishes
  recent dictations to the App Group named by `DictationRecentAppGroup`; the
  store hands them over and starts early cloud text itself, and the Sync toggle
  also calls `setRecentSharingEnabled`. Extensions, Mac and browser dictation
  never join that group. `RC_ICLOUD_ENVIRONMENT` selects the CloudKit
  environment, the recent-sharing environment and the producer spool together.
  See `docs/unified-dictation.md` for ownership, signing and delivery gates.
- **Dictation.** Composer dictation streams PCM16 mono to the selected realtime
  model, ElevenLabs Scribe v2 Realtime by default, through one SpeechKit
  `RealtimeDictation` per dictation. SpeechKit owns its connection, bounded
  audio queue, final commit and finalization wait.
  - `RealtimeTranscription.make` owns the model-to-provider configuration and
    returns the provider-neutral `RealtimeTranscriptionSession` with its gateway
    provider. The session reports the sample rate the microphone must deliver
    (16 kHz for the supported realtime providers), and the capture sink
    resamples to it.
  - The writer opens, capture starts and the `RealtimeDictation` starts
    connecting, with nothing waiting on the network. Each chunk goes to the
    writer, then to the dictation, so an offline dictation still records.
  - At stop, `RealtimeDictation.endInput()` runs as soon as the recovery writer
    finishes, before the audio session is released, so the provider finalizes
    while the session winds down; `finish()` succeeds only once the provider
    finalizes the final commit. Termination and account-change stops cancel the
    dictation first, so they never commit audio that would be discarded. Any `RealtimeDictationError`, including a failed
    connect, an early stream end and a finalization timeout, makes
    `VoiceInputController` transcribe the saved recording once with the
    provider's batch model before reporting the failure. A cancellation keeps
    the recording and propagates.
  - A stop that arrives while the start is still running cancels the start and
    waits for it: capture it already opened is stopped and its audio kept, and a
    start that captured nothing ends quietly and discards its empty recording.
    Any failed start keeps its recording only when it holds audio
    (`closeAfterFailedStart`).
  - Azure MAI-Transcribe-2.5 records locally and uploads FLAC at stop, with
    profanity unmasked and its result still labelled with the
    `azure/MAI-Transcribe-2/batch` library ID shared with Mumla. The public
    router origin buffers progressive uploads, so RemoteCoder does not create a
    `ProgressiveRealtimeTranscriptionSession`. SpeechKit keeps that capability
    for other clients. `DictationUploadAudio` owns the upload format for saved
    Azure recordings and Only Mine's in-memory speaker request.
    Speech sessions never wait for connectivity. SpeechKit fails an upload
    after 8 s without progress; saved Azure audio has a separate 30 s response
    deadline after upload. At stop and outcome changes, VoiceInputController
    persists content-free attempt records through the existing DiagnosticsOutbox.
    Transport metrics reach that same outbox through SpeechRelayTransport.uploadLog.
    Sent bytes at stop stay unknown for upload at stop; outcome logging never
    waits for the outbox flush.
- **Voice messages.** ComposerDocument owns recording runs. Only removal or
  conversion may replace one. ConversationProjection derives playback IDs
  from canonical items. VoiceMessagePlayback owns a single active player.
  The transcript row owns each player and keeps its host mounted while it plays,
  so scrolling past a playing message does not stop it.
  File reads, verification, waveform scanning and decoding stay off the main actor.
- **Saved recordings.** Every dictation is written as it is spoken to
  SpeechKit's `DictationRecordingStore` (`DictationRecordingStore.app` in
  `DictationRecordings.swift`: Application Support
  `RemoteCoder/dictation-recordings`, owner `ExecutionTarget`, at most 5 kept
  for 7 days). It is the provider recovery copy: the PCM16 chunks sent to the
  realtime session are the chunks saved. Azure uploads FLAC; other providers
  upload WAV, or AAC above the smaller of SpeechKit's engine limit
  (`TranscriptionEngine.maximumAudioByteCount`) and the router upload audio cap
  (`GatewaySpeechAccess.maximumAudioByteCount`, under the router's
  64 MiB request body limit).
  - The writer owns write failures. `append` never throws; SpeechKit logs the
    first failure once and saves no later audio. `finish()` throws
    `IncompleteDictationRecording` when a prefix was saved, which stays
    recoverable while the batch fallback refuses it, and the cause itself when
    nothing was saved.
  - `VoiceInputController` finishes the writer before any network call. The
    dictation session discards the audio only after `ComposerDraftStore.appendDictation`
    has saved the text together with its `DictationReceipt` and `flush()`
    succeeds. A crash, kill, failed transcription or failed save leaves the
    recording in the store. `appendDictation` throws instead of reporting, so a
    text that never reached the draft can never authorize a discard.
  - `DictationSession` (`ChatScreenModel`) lists this target's recordings
    when the chat becomes visible, when the scene becomes active and after a
    failed dictation. It discards recordings whose receipt is saved
    (`hasSavedReceipt` ignores pending changes, which a failed save leaves
    behind) and shows the rest as composer tiles that transcribe into the
    current draft. A failed tile reads "Tap to retry" and raises the voice
    error alert; a tile whose recording no longer exists is dropped. A deleted
    tile's recording is excluded from listings until its discard finishes,
    which then restarts the refresh.
  - Receipts expire by age, once older than the recordings' 7-day retention.
    Never remove one because its recording is missing from `recordings()`: the
    list omits recordings still being written and recordings whose owner no
    longer decodes, so the text could be inserted twice after a relaunch.
    `appendDictation` skips the text when its receipt already exists, because
    SwiftData's `.unique` upserts rather than rejecting a duplicate.
- `RemoteCoderTranscriptionService` transcribes saved recordings with batch
  models. A streaming model selected there uses its provider's closest batch
  model. The app keeps no per-engine upload limits:
  a saved recording is capped by SpeechKit's engine limit and the router upload audio
  cap.
- `TranscriptionSettings.swift` is the catalog: `TranscriptionProvider`
  (ElevenLabs, AssemblyAI, Azure Speech) to
  `TranscriptionModel`, each with a `capture` mode.
  - Settings expose Provider, Model and Language. English & Swedish conditions
    automatic detection through SpeechKit, while single languages stay pinned.
  - Retained raw model values keep decoding. Removed OpenAI/Gemini selections
    resolve to the available default; the dead Gemini transcript cleanup is not
    advertised as a library capability. Existing archived results are retained.
- `VoiceInputController` (`@Observable @MainActor`) runs permission prompts, the
  recording lifecycle, and conversion into composer text. It is the only writer
  of `isRecording` and `isTranscribing`; the view model calls its `mark…`
  methods.
- `AudioRecorder` drives a `CaptureAudioSession` (`AVCaptureAudioSession` on iOS:
  recording-only `AVAudioSession`, prefers the built-in
  microphone), delivers PCM16 mono chunks to one `PCM16CaptureOutput`, and tears
  down reliably so repeated taps work. Its private `CaptureEngine` actor owns
  the engine and tap. Neither its work nor the permission read, activation,
  input choice and release of the session runs on the main actor, because each can
  wait for the audio server. On the main actor they froze the screen for
  100 ms or more at 74 of 231 dictation starts in the field, and at 1 of the first
  19 once moved. The recorder reserves each start before suspension and orders complete
  starts, interruption and route changes and teardown through one task chain. Stop
  detaches the sink synchronously and cancels a pending start; session release
  and the next start wait for teardown. `CaptureRelease` marks a stop until the
  session is released, because the audio session is shared by every host's
  recorder, playback and calls: each of them waits for it before taking the
  session, or the late release silences it. For dictation that output appends each
  chunk to the recording writer and then to the `RealtimeDictation`. It pauses
  on interruptions and route changes, and resumes when an interruption ends with
  `shouldResume` or an input route returns.
- The `audio` and `voip` background modes keep dictation and LiveCommunicationKit
  calls running in the background.

## Live Activities and widgets (`Platform/iOS/LiveActivities/`, `RemoteCoderLiveActivities/`)

- `FleetLiveActivityService` keeps one active-tasks Live Activity for every
  configured host. It starts one only outside the background, from a capable
  coordinator's fleet read: a canonical host whose `host/info` advertises
  `fleetLiveActivity`, preferring the automations authority. The coordinator
  stays fixed for the activity's lifetime and alone receives the
  `fleetActivity` token with the device's exact configured host UUIDs; every
  other host's registration omits it. The activity starts with the read's
  content and relevance score only when that content is not empty and differs
  from the content of the last dismissed activity (counts, rows and coverage,
  ignoring the timestamp), which an observed empty read or a newly started
  activity clears; End certification stays with the gateway. Adoption
  seeds the push token from `pushToken` and follows `pushTokenUpdates` for
  rotation. A coordinator whose first read fails is skipped for the next
  capable host in that pass. Each foreground pass rereads the coordinator; when that fails it ends the activity and moves
  to another capable host. Removing the coordinator from the configured hosts ends it.
  Launch keeps one live activity whose coordinator is configured and ends every
  other, including per-host activities from earlier builds, at its first active
  pass. The service counts as in the background until a scene phase says
  otherwise, so a background launch, such as the Voice Mode intent's, adopts
  the live activity but neither rereads, starts nor retires leftovers, and the
  inactive pass on the way forward retires none either: an activity the system
  ended stays on the Lock Screen for hours and the intent relies on it until
  it returns (see below). Without a capable
  gateway, no activity starts. The Mac arm is a no-op with the same API.
  Voice-call activities keep their own owner.
- `RemoteCoderActiveTasksAttributes` carries `startedAt` and `coordinatorID`
  (absent on activities from earlier builds, which are only retired); the
  device registration, not the attributes, holds the exact host set. Its
  content state carries the count of running root conversations (`activeTaskCount`), up to three rows
  shared by `attention` (host, thread, title, `finishedUnread` or `question`,
  completion time) and then `running` (host, thread, title, start time),
  `attentionCount` and `unavailableHostIDs`; all but the count are optional so
  older payloads decode. Rows link to their own host and thread.
  `Shared/AppExtensionContract/` is its single owner, compiled into the app and
  the extension.
- `RemoteCoderActiveTasksWidget` lists chats by name, at most three: first the
  ones waiting for you, then the newest running ones. An accent dot marks an
  unread finished turn, an orange bubble one that also asked a question you have
  not seen, and an arc a running chat. A waiting row shows its completion time; a running row
  shows how long it has run, or only its start time once the
  activity is stale or its host is unavailable. Each row links to its own
  conversation, and a tap elsewhere opens the first row. The count ring appears only
  while more work runs than the rows show; `+N more` counts waiting chats
  without a row. Incomplete coverage shows how many hosts are unavailable. The
  Dynamic Island's expanded view shows the same rows; compact and minimal show the
  question symbol, else the waiting count, else the running ring, else the
  unavailable symbol, which moves to the leading side when the island is
  limited in width. Content is always visible, never `privacySensitive`. The glyph is
  `Assets.xcassets/LiveActivityAppGlyph.imageset`. Render every state with
  `RemoteCoderActiveTasksWidgetPreviews.swift`.
- Every call requests its `VoiceCallLiveActivity`: the Voice Mode intent
  requires a Live Activity (see below); in-app starts and answered agent calls
  request it best effort, since ActivityKit refuses a request from the
  background. A live call that never got one requests it when the app becomes
  active (`VoiceCall.requestMissingLiveActivity`, from the workspace's
  scene-active pass); one the person dismissed is not requested again.
  `VoiceCall` owns its content state (phase, mute, title and the agent's last
  finished line) and publishes only when one of them changes, never per
  transcript delta. `VoiceCallLiveActivity` bounds the host label, title and line in
  UTF-8 bytes, leaving room for encoding inside ActivityKit's 4 KB payload, runs updates one at a time
  and coalesces to the newest state. Teardown starts ending the activity at
  once, after the update in flight, rather than after the gateway stop.
- `RemoteCoderVoiceCallWidget` renders that activity. The Lock Screen and the
  expanded island show the title, phase, timer, caption and Mute and End
  buttons; compact shows the glyph and a phase symbol, limited width and
  minimal only the phase symbol, which shows mute first. A tap opens `remotecoder://chat/call?id=`, which presents
  only that exact call while it is live, never starting one.
- The buttons run `SetVoiceCallMutedIntent` and `EndVoiceCallIntent`
  (`Shared/AppExtensionContract/VoiceCallControlIntents.swift`, iOS app and
  widget only). They are `LiveActivityIntent`s that run in the app and reach
  the call through `VoiceCallControls`, which `VoiceCallCenter` implements and
  the app delegate registers with `AppDependencyManager`. They act only on the
  exact live call id and go through the same LiveCommunicationKit actions as
  the system and in-app controls. Mute follows the in-app rule: only while the
  call is listening or speaking, when the system conversation exists. The
  title and line are `privacySensitive`, so the Lock Screen access setting
  can redact them.
- `RemoteCoderLiveActivitiesBundle` registers the active-tasks and voice-call
  Live Activities. App Intents provide New Chat and Voice Mode quick actions.
- The app's generated Info.plist sets `NSSupportsLiveActivities=YES`.

## App Intents and quick actions (`App/`, `Shared/`)

- The shipping intents are `RemoteCoderVoiceChatIntent` ("Voice Mode") and
  `RemoteCoderNewChatIntent` ("New Chat") in `App/RemoteCoderQuickActions.swift`.
  Both declare iOS 27 `allowedExecutionTargets: [.main]`, so execution and
  default-setting reads belong to the main app.
  - New Chat is a launcher: `supportedModes: [.foreground(.immediate)]`, and
    `perform()` only enqueues a request.
  - Voice Mode adopts the iOS 27 `@AppIntent(schema: .phone.startCall)`
    schema as an `AudioRecordingIntent` with
    `supportedModes: [.background, .foreground(.dynamic)]`. Its `destination`
    is the model (`CodexModelEntity`, a `.phone.phonePerson` entity) and its
    `audioVisualMode` rejects video. The schema is what lets callservicesd
    validate user intent for the outgoing `StartConversationAction`; without
    it a background start fails with CallKit `invalidAction`. `perform()`
    starts the call itself through `ChatWorkspaceModel.startFreshVoiceCall`,
    so Siri and the Action Button start it on a locked device. AppIntents
    traps an `AudioRecordingIntent` whose `perform()` returns with an active
    audio session while the app shows no Live Activity, and only a
    `LiveActivityIntent` may request one from the background, so the intent
    adopts both.
    `VoiceCall.startWithLiveActivity` requests the call's
    `VoiceCallLiveActivity` under the call's own id in the same main-actor
    step that reserves the call, before any audio, and also when the intent
    rejoins a live call without one. Siri allows that background request only
    while the app shows no Live Activity: with the active-tasks activity
    showing, including one the system ended that is still on the Lock Screen,
    the request fails with "Target is not foreground", while the Shortcuts app
    and the Action Button allow it regardless. The call then starts without its
    own activity when `FleetLiveActivityService.isShowing` confirms the
    active-tasks one: AppIntents accepts any Live Activity of the app, and
    callservicesd accepts the start (test iPhone, iOS 27, 2026-11-20;
    [tracker #1152](https://github.com/emileberhard/tracker/issues/1152)). It
    fails the intent only when the app shows no Live Activity at all, such as
    when Live Activities are off. Until the call has its own activity, the
    active-tasks one is all that satisfies that check, so nothing in the app
    may end or retire it before the app is active, and the scene-active pass
    requests the call's activity before the fleet pass can retire a leftover.
    That call's teardown ends only its own activity, and `VoiceCall` ends any
    a crashed process left behind before its first intent start. On an unlocked
    device it then enqueues `.presentVoiceCall` with that call's id and
    continues in the foreground. The router can hold that request for up to
    60 s, so it shows the call only while that exact call is live, through a
    `VoiceModeEntry.presentCall` cover whose task never starts a call: a call
    hung up before the app came forward stays ended. A start that
    fails before `perform()` returns is thrown to Siri or Shortcuts. Its default
    `authenticationPolicy` lets anyone holding the locked phone start a call.
- `App/RemoteCoderAppShortcuts.swift` is the single `AppShortcutsProvider`, which
  puts the intents in Siri, Spotlight and the Action Button picker; without it
  they are reachable only from inside the Shortcuts app. Every phrase
  must interpolate `\(.applicationName)`; App Intents silently drops phrases
  without it. Voice Mode is listed first, because the first entry gets priority
  presentation.
- **One request shape, one transport.**
  - `Shared/AppExtensionContract/RemoteCoderDeepLinks.swift` owns `RemoteCoderQuickAction`,
    `RemoteCoderQuickActionRequest` and the `remotecoder://` vocabulary. It
    compiles into the app, the widget and the share extension.
  - Intents and deep links both produce a request and hand it to
    `ChatWorkspaceModel.events`, the `ExternalEventRouter`. `ChatWorkspaceModel.openDeepLink(_:)`
    is the single owner of `remotecoder://` URL resolution, used by both
    `ChatRootView.onOpenURL` and `ConversationTranscriptView`'s `openURL`
    action so in-app conversation links switch in the current window without
    bouncing through LaunchServices. A conversation link selects one thread
    or a fresh draft in an absolute host directory (`cwd`). Resolve the host
    uniquely, preserve other drafts and never submit linked text. The router holds the
    latest event in memory for at most 60 s and delivers it once to the
    registered active main screen while separately tracking `keyScreenID` for
    `QuickEntry`.
    A completion-notification tap does not expire; it waits
    for navigation to be ready. There is no app-group event queue: shared
    files wait in the share inbox, and only their share id travels as an event.
  - Do not add a second queue or URL parser in an extension.
- Each stable `ChatRootView` registers its attached window with the router and
  reports activity through `WindowActivity`, including while no selected screen
  exists. The selected `ChatScreen` supplies presentation actions; the root owns
  no-screen preparation and the opening event slot, and detach unregisters the
  window. `ChatRootView` owns `onOpenURL`. Workspace bootstrap, scene lifecycle, notification
  routing and teardown belong to the stable `ChatRootView` root, which runs
  before a host's chat model exists. The selected screen never owns
  workspace startup or teardown.
- **Windows.** Both apps run a single chat window: iPhone and iPad use
  `WindowGroup` (`UIApplicationSupportsMultipleScenes` is false in
  `Config/InfoPlists/RemoteCoder-Info.plist`), and Mac uses `Window("RemoteCoder", id: "main")`
  with `.handlesExternalEvents(matching: ["*"])` and `.handlesExternalEvents(preferring: ["*"], allowing: ["*"])`
  so external `remotecoder://` links reuse the single window instead of opening
  another. Native window tabbing is disabled; do not add multi-window or tab
  commands. Use the sidebar to switch chats.
  - On Mac, `RemoteCoderMacAppDelegate` returns `false` from
    `applicationShouldTerminateAfterLastWindowClosed(_:)` so menu bar status,
    `QuickEntry`, APNs, and dictation stay alive when the main window closes,
    and reopens the main window from `applicationShouldHandleReopen(_:hasVisibleWindows:)`.
  - Workspace operations (send, model picker, new chat, navigation) act on the
    key window, and its selection is mirrored into `HostStore.activeHostID`.
    `WindowActivity` owns key tracking. On iOS the key screen is the scene
    that last became `.active`. On the Mac the main window is active while open
    and key status follows `appearsActive`. Anything that sends from its own
    surface (the quick-entry panel) makes its `ChatWindowModel` key first.
  - Mac surfaces outside the main window (Dock menu, menu bar item, notification
    taps, quick entry's Open in Window) deliver through
    `ExternalEventRouter.summon`, which queues/delivers the event and invokes
    `openMainWindow` (`openWindow(id: "main")`) to open or bring forward the
    single main window. Main window and Settings attach the opener so it exists
    even when only Settings is open.
- **Quick entry (Mac).** `QuickEntry` in `Platform/macOS/` is the one owner of
  the ⌃⌥Space hotkey and its panel. `GlobalHotKey` uses Carbon
  `RegisterEventHotKey`, which works in the App Sandbox without an entitlement
  or TCC grant; a global `NSEvent` monitor would need Accessibility. The Chat
  settings toggle registers and unregisters it, and `stop()` runs on
  termination. Each opening attaches its own `ChatWindowModel` on a fixed draft
  slot (`attachDraftWindow(slot:)`), makes it the key window while the
  non-activating `FloatingPanel` is key (`setWindowKey`), sends through
  `workspace.send(from:)` and detaches it on close. Open in Window delivers
  `.openConversation(address)` through `summon`; the panel's screen never
  registers with the router. Keep the shared send path, attachment strip
  and recording controls so every item in the destination draft is visible.
- **Voice Mode intent parameters: Model, Reasoning Effort, Fast Mode.**
  - `App/CodexIntentOptions.swift` projects the same visible new-chat models the
    composer offers, and `VoiceModeIntentOptions.swift` filters effort and speed
    with `IntentParameterDependency`.
  - `perform()` passes the raw choices (model id or App Default, effort or
    App Default, and Fast Mode) to `startFreshVoiceCall`, which restores the
    cached accounts and model list before the shared `prepareVoiceCall` validates
    them. A cold background launch with no usable cache can fail with an unloaded model list, and
    the error reaches Siri or Shortcuts.
  - The entity query resolves ids through the full catalog, so an explicitly
    chosen model that is hidden in Settings still runs. An id the host no longer
    reports keeps its identity and fails visibly at processing, as does App
    Default with no loaded model list.
  - Processing derives the provider from the raw id and validates once. Errors
    name the cause: an unavailable host, a model list not yet loaded, a model
    the host no longer reports, or no visible model.
  - The summary's static When condition names only the Claude aliases, because
    the Codex list is dynamic. For Codex models without a fast tier, Fast Mode
    offers only Off.
  - App Default model and effort resolve the new-chat settings at processing
    time. Explicit unsupported efforts fail visibly, and app-default efforts
    clamp to the model's visible range. Fast Mode is off for unsupported models.
- **Voice settings.**
  - `startsFreshVoiceChat` is the only voice flag. The Voice Mode intent sets it
    to start a new conversation and clear the chat.
  - Optional shortcut settings apply directly without rewriting new-chat
    defaults; unconfigured entry points use those defaults. Composer entry
    preserves the selected chat, model, effort and speed.
  - `prepareRealtimeVoiceConversation` always captures the selected effort;
    never silently force fresh calls to medium.
  - The composer and voice-header pickers share serialized
    `conversation/settings/update` requests. Reconnect keeps loaded thread
    settings and merges the latest acknowledged selection after every
    preparation suspension.
  - Without a gateway header, changes stay within the conversation's provider,
    and switching provider starts a new chat. A header-managed chat saves its
    choice through the header form like the composer. `startNewConversation()`
    restores the new-chat settings. A call already in flight is rejoined, never
    restarted.
