# RemoteCoder system architecture

Delegated-work identity, the subagent roster, controls and history filtering are
defined in [Conversation agents](conversation-agents.md). [Glossary](glossary.md)
defines the vocabulary used here and names each term's owning type.

RemoteCoder is the integration root for one shared agent stack on each Mac. It
owns the iOS client, authenticated gateway, matched Codex package, lifecycle
installer, and public compatibility pins. The approved Codex source owns its
narrow patch set; private operator configuration and persistent repair jobs live
in the deployment repository. See [repository-model.md](repository-model.md).

This document maps the current system. Protocol details, operational commands,
and volatile release identity remain in their focused sources linked below.

The [gateway scheduling contract](owned-operations.md#gateway-scheduling)
names the owner of macOS gateway QoS, agent child priority and runtime guards.

## Per-host topology

```text
official ChatGPT macOS ───────────────┐
external Codex agents ────────────────┼─ independent Unix WebSockets
RemoteCoder iOS ─ authenticated gateway ─┤
                                      ▼
                         one managed codex app-server
                                      │
                         ~/.codex rollouts + state DB

RemoteCoder iOS ─ authenticated gateway ─ Claude Code stream runtime ─ native login or optional router
```

Each Mac owns exactly one managed Codex app-server, using `~/.codex` and its
`app-server-control/app-server-control.sock`. Native logins provide basic chat;
an explicitly configured llm-router can own provider identities instead; the gateway exposes only `default-codex` and `default-claude`
contexts ([Provider accounts](provider-accounts.md)). Sharing means sharing the
process and persisted thread store. Every client keeps a separate protocol
connection, performs its own `initialize`/`initialized` handshake and retains its
own request ids, subscriptions, notifications, and server-request ownership.

ChatGPT macOS receives the managed socket through its official external
app-server launch environment. Its app bundle remains unmodified and no private
fallback app-server may remain. The gateway keeps Codex remote control disabled,
so the app-server holds no connection of its own to chatgpt.com; its ChatGPT
traffic goes through llm-router, which forwards it without device identifiers. A host listed
in the private `~/.remote-coder/host-profiles.json` has automatic Desktop management
disabled when configured. RemoteCoder never opens the app there and removes
the periodic helper, while gateway startup still publishes the managed socket
in the Aqua launchd environment for manual ChatGPT launches. Other clients share
the app-server unchanged.

RemoteCoder iOS reaches the host gateway over its authenticated WebSocket. One
downstream connection maps to one upstream app-server connection. Gateway-local
operations such as Claude history pages, `daemon/activeTurns`, command execution,
push delivery, and Claude translation do not change that connection ownership.

External Codex agents use the managed app-server proxy and therefore get their
own connection without spawning another daemon. `host-daemon-rs/AGENTS.md` owns
the topology, runtime package, restart and recovery contracts.

## iOS ownership layers

The app is a tree of owners. Each owns its state and lifetime, and a lower layer
never reaches into a higher one.

```text
RemoteCoderApp / RemoteCoderMacApp  scenes only; reads the aggregate scene phase
├─ macOS only: AttentionCenter      Dock badge and menu, menu bar item; owned by the app delegate
└─ RemoteCoderAppModel              process lifetime; owned by the app delegate on both platforms
   ├─ ChatWorkspaceModel            registry and cross-target flows
   │  ├─ ExecutionTargetRegistry ─▶ ChatTargetModel   one per physical host
   │  ├─ HostServices               one per physical host
   │  │  └─ AutomationManagement   primary service host service inventory/history, shared across windows
   │  ├─ ChatWindowModel            one per scene: selected target, drawer state, screens
   │  ├─ ExternalEventRouter        deep links, quick actions, intents and taps, routed to a screen
   │  ├─ CompletionNotificationCenter, NotificationSurfaceRegistry, PushTokenSources,
   │  │  NotificationAuthorization
   │  └─ LaunchRestore, BoundedFanOut
   ├─ VoiceCallCenter               one call per app, addressed by ConversationAddress
   ├─ AppEnergyMonitor
   └─ iOS only: IncomingCallCoordinator, LiveNavigationSetupController
Window (scene) ─ ChatRootView ─ ChatWindowModel ─ ChatScreenModel   one screen per target, the selected one shown
```

`RemoteCoderApp` holds one `@State` root in `App.swift`, the `RemoteCoderAppModel`;
the chat root (`ChatRootView`) owns bootstrap and teardown and forwards scene
phase, notification taps and token updates to it. `ChatTargetModel` owns one
target's gateway connection, activity, turns, questions, model catalog and
lifecycle, delegating to `TurnRegistry`/`RunningTurn`, `TurnDispatcher`,
`TargetLifecycle`, `GatewayEventPump`, `TranscriptRecovery`, `QuestionReplica`
and `ConversationWarmer`. `ChatScreenModel` owns what one window presents: the
conversation, its transcript subscription, the composer, the drawer and alerts,
through `HistoryEdgeReader`, `DictationSession`,
`ConversationSettingsSelection` and `ScreenAlert`. `ChatWindowModel` owns one
scene's selected target, drawer state and its `ChatScreenModel` per target; the workspace attaches it when the scene's root
appears and detaches it when the root disappears.

Deferred New Chat composer focus belongs to the window's `OwnedTasks`.
Navigation, drawer opening, covering presentations, hiding, inactivity and
detach cancel it. After the cover-dismissal wait, the request must still name
the selected screen and its exact transcript presentation before it applies focus.
`ComposerPresentations` owns the composer's sheets and popovers; the root's
focus guard reads that same state while a presentation remains open. Software
keyboard dismissal cancels a pending request while retaining Mac editor focus.
A completed send may dismiss focus only in its originating, still-presented transcript.

Rules:

- **Windows attach and detach.** A window never tears down a target or a host.
  Teardown happens on app termination (`RemoteCoderAppModel.terminate()`) or
  target retirement. The Mac closes intake, joins admitted work and delays
  termination until every live or already-retiring target has flushed its drafts, checkpoints,
  conversation marks and voice history (`ChatWorkspaceModel.flushForTermination()`).
  Save failures or operations still pending after five seconds name the affected
  host/category in one alert. Keep Open restores intake through activation/reconnect
  after the same admitted work drains; Quit Anyway accepts incomplete work.
  A SIGTERM, as the installers send, makes the quit unattended, even one already
  under way: it waits up to sixty seconds for the same flush, logs anything
  incomplete and quits without the alert, dismissing one already shown, because
  nobody would answer it; the release installer waits ninety seconds for the exit. The signal handler requests that
  quit through `RunLoop.main.perform`, never from its main-queue block: the
  delayed termination's nested run loop cannot drain the main queue while a
  main-queue block is running, so the flush would never start and the app
  would keep taking input while every main-actor task stalled. The alert runs
  from a run-loop block for the same reason: shown from a main-actor task, it
  held the main queue, so admitted work and the SIGTERM handler waited for a click.
- **"Visible" is three signals** (`TargetPresentation`). *Presented*: some window
  shows the target; it gates loops, warming, deferred refresh and observation.
  *Key*: the key window's target; it gates the audio route, haptics and the
  log-export host. *Leave*: each screen runs its own leave actions (flush the
  draft, finish dictation, close the file reader). With one chat window (iPhone, iPad and Mac) all three coincide.
- **Single chat window.** Both iOS and Mac show at most one chat window at a
  time, so at most one conversation is presented and `ConversationState`'s
  `HistoryWindow` has a single viewer. Mac uses `Window("RemoteCoder", id: "main")`
  with `.handlesExternalEvents(matching: ["*"])` and `.handlesExternalEvents(preferring: ["*"], allowing: ["*"])`,
  and `ChatWorkspaceModel.openDeepLink(_:)` handles `remotecoder://` URLs
  in-process for both transcript links and system `onOpenURL` deliveries so
  clicking a conversation link switches in place instead of opening another
  window. `QuickEntry` attaches a temporary `ChatWindowModel` on its fixed draft
  slot (`attachDraftWindow(slot:)`) without registering as an event screen.
- **Workspace flows take the originating screen.** Send and question answers receive the `ChatScreenModel` that started
  them, never the key window's selection.
- **The workspace routes events to screens.** `ExternalEventRouter` holds one
  event and delivers it once to the registered active main screen while
  separately tracking `keyScreenID` for `QuickEntry`. Quick actions and deep links expire after 60 s; a
  completion-notification tap does not, and waits until navigation is ready.
  The stable `ChatRootView` owns registration and window activity even
  while its selected screen is loading or unavailable. The selected screen supplies
  its current presentation actions; replacing it never unregisters the window.
  A no-screen New Chat resolves through the existing new-conversation target owner,
  restores cached accounts only when needed and selects a ready configured target.
  It never joins unrelated target retirements or substitutes an unavailable preferred
  account. Not-yet-mounted presentation events share one root-owned slot;
  newer events cancel older preparation, and detach cancels it and unregisters.
  Admission captures the workspace navigation generation before scheduling;
  queued or suspended work checks that same generation before any mutation and
  cannot supersede later navigation or adopt its generation.
- **Selection.** Each `ChatWindowModel` owns its selected target. The
  conversation list is target-scoped and a screen holds only what it presents.
  The key target comes from the key window, and its selection is mirrored into
  `activeHostID`, the persisted last-used host, which workspace navigation,
  Shortcuts and direct exec follow.
- **Windows.** iPhone and iPad run one window
  (`UIApplicationSupportsMultipleScenes` is false in `Config/InfoPlists/RemoteCoder-Info.plist`). The Mac
  app runs one main `Window("RemoteCoder", id: "main")` alongside Settings and
  the `QuickEntry` panel; native window tabbing is disabled and the sidebar
  switches chats. Closing the main window keeps the Mac app running (via
  `applicationShouldTerminateAfterLastWindowClosed`), and Dock reopen or
  `ExternalEventRouter.summon` reopens or brings forward that single window.
  Send, the model picker, the question editor, voice-call binding, dictation
  hand-off, the foreground-refresh throttle and observation reconciliation
  resolve through the key window rather than the originating one.

| Invariant | Owner |
|---|---|
| Retirement fence | `ChatTargetModel` (`TargetLifecycle`); the workspace rebinds screens of a retired target, and screen publishes recheck the fence |
| Scene generation | `RemoteCoderAppModel` → targets; the phase is active if any scene is active, background only when all are |
| Background grace | `TargetLifecycle` via `BackgroundExecution`, from the aggregate background |
| Audio route | The key target, if not retired: exactly one owner |
| Voice-call owner | `VoiceCallCenter` (target and address), shown by the key window's screen for the call's target (`voiceCallOwner`) |
| Notification navigation fence | `CompletionNotificationCenter`; surfaces are per scene (`NotificationSurfaceRegistry`) |
| Launch restore | `LaunchRestore` |
| Refresh fan-out | `BoundedFanOut`: key target first, then presented targets, then the rest |
| Transcript identity | `ChatScreenModel`, per screen |
| Draft ownership | `ComposerDraftStore` lookup; the current draft is held by the screen |
| Observation capture | `ConversationObservationCoordinator`, one per target, holding the threads its presenting screens want |

## iOS host ownership

The phone talks to every configured gateway at once. One `ChatWorkspaceModel`
owns one `ChatTargetModel` per execution target, and that model's host id,
`GatewayClient`, history and metadata services, `ConversationIndex` and
`HostDirectories` are immutable for its
lifetime. Choosing another host changes only which model is presented; the
others keep their sockets, drafts, selected conversations and running turns. A
host whose endpoint or token changes is retired and replaced, never rebound, so
no thread- or turn-keyed state can cross gateways.

Retirement is a synchronous fence, not a request. Because the outgoing model and
its replacement share the same host-scoped files, the model is marked retired and
its bootstrap, warm-up and turn-dispatch tasks are cancelled *before* it leaves
the registry; closing the socket and the host directories
follows asynchronously. Every suspension point in bootstrap, the foreground pass
and turn dispatch rechecks that fence when it resumes, and the foreground pass
additionally carries a scene generation, so work that resumes after the app is
backgrounded — or after its host is gone — stops rather than restarting polling,
sending a turn or publishing device-wide state. Each scene phase supersedes the
previous phase's pass, so a background pass that resumes after the app is active
again stops before backgrounding the remaining hosts. Fan-out over hosts is bounded and
slides (`BoundedFanOut`: three at a time, key target first, each worker taking the
next host as it finishes), so one unreachable gateway delays only itself.

Conversation identity is `(host uuid, thread id)`. Thread ids are unique only
within one gateway, so the merged sidebar, selection, pins, forks and completion
routes all carry the host. Rows from every host are ranked together below a Pinned
header, or grouped into project sections (see *Conversation drawer order*), with
the composite address as tie-breaker, and a host that fails
to refresh keeps its cached rows and owns its own error message. The drawer is
opened by an accessible control (`open-conversations`), not only by a horizontal
drag.

`ConversationDrawer` (`Platform/iOS/`) is a UIKit container that holds the
history and the chat in separate hosting controllers. The chat moves aside as a
rounded card over the mounted history, with an adaptive width and a visible
strip for dismissal. Both panels fill the screen and take their safe areas and
the keyboard from UIKit, so a notice that must stay visible beside an open
drawer belongs outside it, as the account and draft notices do in
`ChatRootView`.

One normalized progress value (0 closed, 1 open) places the card, the sidebar
parallax and the dismissal scrim. `DrawerMotion` owns it as a state: resting,
following a finger, or sliding. A slide is a Core Animation spring that the
render server draws, so it keeps moving while the main thread builds the next
chat. The app computes the drawn position from the spring and the animation's
committed start time instead of sampling it per frame. A slide reaches the
render server with the app's next commit. `handOffMotion()` commits a slide
that has not left yet. Presenting another chat would hold that commit, so
`TranscriptCrossfade.leave()` commits the slide together with the fade first.
Neither a finger nor a slide runs a
SwiftUI update.
Rest and drag offsets are rounded to whole device pixels. The sidebar's width is
fractional (76 % of the screen, clamped), and a sub-pixel offset changes how
UIKit-backed descendants, such as the history list's scroll view, round to the
pixel grid. Their width then flips by a pixel from frame to
frame, and text that fits within a pixel re-wraps or truncates while the drawer
moves: a sidebar row title jumped between two line breaks on every frame of the
slide.

The drawer is deliberately not a scroll view. It used to be a horizontal
`ScrollView` wrapping both vertical scroll views, and a moving UIKit scroll view
captures the next touch to stop itself: during the drawer's opening or closing
motion it swallowed the whole first drag on the history list or transcript, and
a coasting transcript swallowed the first horizontal swipe meant to open the
drawer. One `UIPanGestureRecognizer` on the container owns horizontal drags over
both panels and is composed through its delegate's failure requirements:

- Vertical-only scroll views (transcript, history list, composer text) wait for
  the drawer pan to fail. A horizontal first gesture therefore opens or closes
  the drawer even while they decelerate, and a vertical one fails the pan and
  scrolls them.
- Horizontally scrollable descendants (horizontal overflow or bounce) take
  precedence: the drawer pan waits for theirs to fail.
- The pan begins only when the movement is horizontally dominant and the drawer
  can move in that direction.

Because nothing around the panels is a moving scroll view, whichever panel is
visible scrolls on its first touch, including during the drawer's own settle.
Rows keep their standard buttons, context menus and accessibility actions at all
times; a tap during drawer motion selects normally. UIKit hit-tests a sliding
panel where it will rest, so the container sends a touch during a slide to the
panel drawn under it. A closing chat takes touches once it is within 8 points of
rest; until then it absorbs them, so a second tap cannot land on a moving control.

Dragging moves the progress 1:1 with the finger, and grabbing the drawer during
a settle continues from its drawn position. On release, the resting side comes
from the position plus 0.3 seconds of the release velocity, so a short flick of
about 40 points at roughly 450 points per second is enough to open or close it,
while a slow drag still rests on the nearer side. A critically
damped spring (200 ms opening, 145 ms closing) carries the release velocity,
limited to the fastest that cannot overshoot the resting edge.
Button, conversation-selection and accessibility requests call
`DrawerPresentation.move(open:)`, which starts the same spring from the current
position and velocity in the same call and updates the open state, with the work
that follows it, on the next main-actor turn.
Reduce Motion removes their travel and the sidebar parallax. A request that
arrives during a drag ends that drag's control, so a later finger lift cannot
reopen a drawer that a selection closed. A drag that begins from the closed
state leaves the settled-closed state at once, which pauses preparing earlier
messages. `isOpen` changes only after the release and arranges the list behind
the slide. A drag still held after 120 ms arranges it under the finger.
Switching conversations from the drawer is refused while the composer is
recording: the drawer stays open, plays `refused` feedback and shows a transient
notice in its bottom status area. The recording waveform is not a decoration and
keeps sampling while the drawer covers the chat. `AudioLevelMeter` turns each
microphone buffer (about 100 ms) into one bar level per 25 ms window and yields
them as one batch to each live waveform subscriber. Each subscription keeps at
most eight newest batches and removes itself on cancellation; one Mac window
cannot take over another window's levels. `ComposerWaveformView`'s cancellable task appends each batch
in one Core Animation transaction; `ComposerWaveformRenderer` recycles at most
140 rounded bar layers and lets Core Animation glide their shared position over
the batch's duration. Only arriving bars change geometry. Coordinates rebase
within the bounded layer ring, so long recordings cannot grow its state.
It stays still until the first audio arrives (about 250–350 ms). Under energy
pressure it steps once per batch, normally 12 points per 100 ms. Reduce Motion,
an inactive scene or hidden visuals stop consuming levels and animating,
preserving the visible bars; the meter continues processing captured audio.

`AudioRecorder` owns the main-actor capture intent and audio-session lifecycle.
Its private `CaptureEngine` actor owns the audio graph and tap, including the
blocking prepare/start and teardown. Session calls leave the main actor too.
Complete starts, route changes, pauses, resumes, resets and session release are
ordered through one task chain. Stop immediately closes
the synchronized PCM16 sink and cancels any pending start; cancellation is checked
after each start suspension, and failed/cancelled starts reset the graph before
the chain admits another operation. Session release waits for engine teardown.
The SDK tap callback only touches the lock-owned meter and PCM16 sink.
Disclosure feedback fires on finger lift after a drawer drag, including a slow
drag released at the endpoint. It uses the shared gesture
feedback modifier in that same update, with no delayed completion pulse.

Host-local client state is per host: `RemoteCoder/hosts/<host uuid>/` (`HostStorage`
scoped by `StorageScope`) holds the conversation index, conversation metadata,
thread-header cache, usage snapshot, voice history and conversation marks
replica, and the working directory uses a host-suffixed defaults key (as pins
did before they became gateway-owned marks). A one-shot migration splits pre-multi-host state
across the configured hosts, moving only entries with exactly one provable owner
(the active host for the single working directory; the one host whose cached
history contains the thread for pins and conversation mappings) and reporting the
rest instead of copying an ambiguous mapping everywhere. Legacy files and keys
are left intact, and provider-owned data is simply refetched. The migration is
synchronous and runs while the workspace is constructed, before the first chat
model exists: the conversation index, pin store and working-directory default each
read their state once at construction, so a migration that ran afterwards was
overwritten by its own consumers. There is no shared working-directory fallback
either — the bundled path belongs to one machine, so a host without its own
resolves its remote home and the chat header offers "Choose Folder" until then.

Device-wide services remain single but become host-aware. A completion
notification resolves to the one host that knows its session; two owners ask the
user rather than opening the wrong machine's chat. An explicit host id in the
payload wins, but a payload naming a deleted host is unresolved rather than
matched by thread id against a surviving gateway, and there is no fallback to the
visible host: a thread older than every cached page is probed with `thread/read`
on each host instead. The owning host opens the conversation before it becomes
visible, so the tap never shows that host's previous conversation, which could
otherwise be marked seen. A cached session opens at once; only an uncached one
waits for a history refresh first. Broker delivery owns notification
presentation. The app accepts both Codex and Claude payloads, shows one in-app
banner in foreground, and leaves inactive/background presentation to iOS. The
socket completion path never creates a second banner, including during replay.
Before broker delivery, the gateway uses the Agents owner's bounded ancestry
lookup for completion, question, explicit tool and recovery-failure alerts.
Verified delegated children are silent; unverified ownership is journalled and
suppressed. This affects only delivery, leaving child cards and parent callbacks
intact. A root may surface a need through its own conversation.
The workspace owns a persisted 256-event ledger keyed by host and the gateway event ID.
Legacy account fields do not split delivery identity.
A scene-bound non-key window renders the one banner above sheets, Voice Mode,
and workspace loading/configuration. Only its measured banner accepts touches,
and its expiry starts after rendering. Malformed/future payloads retain delivered
copy without invented navigation. A single navigation task and generation fence
all notification reads before selection or question focus can change. Exact open-conversation matching
uses host and thread; a missing host cannot prove a match. A device
registration includes its app-configured host UUID, stored with that device's
tokens, so an alert is stamped with the host of the device it is sent to and a
rotated token cannot borrow another registration's host.
Automatic conversation alerts require the app setting and APNs
authorization/delivery; there is no separate socket-only alert channel when
permission is denied. A callback received during a transient inactive state
(for example Control Center or the lock transition) uses the system surface,
even if its conversation was visible before that transition. It never consumes
an invisible in-app banner. An alert delivered while iOS suspends the app does
not invoke the foreground callback; removing socket banners prevents a replay
alert on activation, but the foreground ledger cannot prove that iOS displayed
an earlier background delivery. Likewise, a first delayed completion received
after leaving a conversation can still alert: the current payload has no
canonical turn ID with which to prove that the attention owner already marked
that completion seen. Event IDs and wall-clock times are not parsed as proof.
Explicit
spoken notifications may play their audio with the in-app banner; generic
operator alerts also use that banner in foreground. The
workspace runs one active-tasks Live Activity for all configured hosts; one
coordinator gateway merges current peer reports
([Fleet Live Activity](fleet-live-activity.md)).
Attention counts describe known attention and never claim complete question
coverage. Startup restores previously known question subjects from bounded
question-state discovery and saved attention rows through the existing passive
observer. Restoration readiness is separate from retained watches; absent or
unavailable required watches block empty publication and End. Question-free
sidecars do not certify the complete native history inventory. Known running and
unread state continues independently. Claude restart recovery stays unavailable until its
journal is readable and settled and resumed starts reach the turn ledger.
The host-default scope must provide fresh state before host publication;
startup discards retired scopes. Unreadable durable state or an unfinished
restoration cannot certify an empty host. A local report superseded by a newer
snapshot keeps its rows but cannot certify empty or End until the newer report
replaces it.
The gateway publishes the same epoch- and revision-scoped attention snapshot
through `daemon/liveActivity` and `daemon/liveActivity/changed` and APNs. Before
inactivity the app retains that snapshot, so an attention-only activity starts
with its actual rows; the gateway owns later updates and normal End,
so an idle host may retire only its own activity (and host-less ones from
earlier builds). Audio is one route and one system conversation: hiding a host
completes its in-flight
dictation into its own draft and releases the microphone, a live call ends only
when *its* owning host is retired, and the voice surface presents the call's
owner rather than the sidebar selection. Log export follows the visible host.

### LAN route

A host's configured address is usually its tailnet address. When the gateway
sets `RC_CODEX_GATEWAY_LAN_PORT`, it also serves the same routes over TLS 1.3 on
every IPv6 and IPv4 address, with a persisted P-256 key and a certificate for its
`<host>.local` name (see `host-daemon-rs/README.md`, *LAN TLS
listener*). Its authorized `/health` publishes that listener as
`lanEndpoint: {host, port, spkiSha256}`, or `null` when it is not serving.

`GatewayRoutes` (`Core/Sources/RemoteCoderCore/Hosts/`) owns the choice for one
host and is shared by its services through `HostServices`. It
learns `lanEndpoint` from `/health` after a connection, at most every ten
minutes, and caches it in the host storage directory as `lan-endpoint.json`,
tagged with the configured address it was learned from; a cache from another
address is ignored. The pure `GatewayRoutePolicy` decides:

- LAN is offered only with a learned endpoint while `NWPathMonitor` reports a
  usable Wi-Fi or wired interface. Cellular never carries it.
- `GatewayClient` races LAN first with a 2-second budget, then the
  configured address (see *Switching routes*). A LAN failure suppresses LAN for five minutes, until the
  network path identity or the endpoint changes, and relearns the endpoint over
  the configured route so a rotated key or a renamed host is picked up. The
  existing monitor compares `NWPath` snapshots and carries an opaque identity
  in `GatewayNetworkPath`. A duplicate snapshot preserves cooldown and verified
  LAN state; a different identity clears both even when local availability
  stays true.
- A failed LAN attempt closes only its own socket; only the winning route's
  socket is installed and initialized. Receive and send failures before
  `initialize` completes belong to that attempt; a late send failure from a
  replaced socket cannot disconnect its successor.
- An idle connection on the configured route moves to LAN (see *Switching
  routes*). The client requires no pending request, no running turn in a
  conversation on screen, no voice call and a foreground app, and probes LAN
  `/health` first.
- File uploads and downloads use LAN only after the current endpoint has been
  proven on this network path, and retry over the fallback routes after a LAN
  transport failure. Download application errors do not trigger transport
  fallback.

The LAN session trusts nothing but the pin: `GatewayLANTrust` accepts the
server only when the leaf certificate's P-256 SubjectPublicKeyInfo hashes to
the learned `spkiSha256`, and cancels every other challenge, so the bearer is
sent only after that handshake. A spoofed `.local` responder gets no request.
With no learned pin there is no LAN route.

### Relay route

The relay is a second way to reach the LAN listener when the configured
(tailnet) address fails, with no Tailscale on the phone, the host or the
control plane. A Stockholm VPS accepts TLS on its IPv4 literal, admits only
authenticated `CONNECT` requests for each host's relay name, and reaches each
host's LAN listener through that host's reverse SSH tunnel. Inside, the app runs
the same pinned LAN TLS, so the VPS sees only ciphertext.
[`relay-route.md`](relay-route.md) owns the server, tunnels and security
boundary.

The gateway serves its relay route on the authorized, uncached `GET /relay`
(`{proxyHost, proxyPort, proxySpkiSha256, targetHost, targetPort, username,
password}`; 404 when the host has none, 503 when its file is unreadable),
never in `/health`, which tools print. `GatewayRoutes`
reads it in the same learn cycle as `lanEndpoint` and keeps it in the device
Keychain (`KeychainGatewayCredentials`, scope `.relayRoute`), loaded on first
use inside the actor and tagged with the configured address it came from.
Only a 404 removes the cached route; any other failure keeps it. Its
sessions dial the proxy through `ProxyConfiguration(httpCONNECTProxy:)`, pin the
proxy's SPKI in a TLS verify block, answer its 407 with `applyCredential`, and
reuse `GatewayLANTrust` for the inner handshake. The relay ends at the LAN
listener, so it is offered only with a learned LAN pin.

`GatewayRoutePolicy` orders routes: LAN when it may work, then the configured
address, then the relay. Connections race them in that order (see *Switching
routes*). HTTP exchanges go through `GatewayRoutes.send`, which tries a verified LAN,
then the route the gateway connection currently uses, then the rest; it moves on
after a transport failure and stops at any gateway answer. A mutation
(`GatewayTraffic.mutation`, such as an account change) moves on only when the
failure proves the request never reached the gateway: an unresolvable or
refused host, no network, or a TLS failure the system reports. A rejected pin
cancels the challenge, and a timed-out or lost write fails too, instead of being
repeated over another route.

- The configured route and the relay fail only on a broken network path:
  timeouts, unresolvable hosts, lost connections, TLS or proxy failures, and an
  expired receive deadline. A refused connection fails at once and an HTTP
  error is the gateway's answer, so neither reorders routes by itself; when a
  later route connects in the same attempt, every route that failed before it
  is demoted whatever its error. A failure from an attempt that started before
  the latest network path change is ignored. An attempt in which no route
  connects demotes none: when the gateway itself is down, the client's
  reconnect schedule backs off instead.
- A failed fallback goes behind the other one while it backs off, exponentially
  from 60 s to ten minutes; it is never dropped. A connection or exchange
  success, a new relay or a new network path clears the backoff.
- With a relay known, the configured WebSocket handshake gets 5 s instead of
  10 s; the relay gets 10 s.
- An idle connection moves to a preferred route (see *Switching routes*): from
  the configured route to a probed LAN, and from the relay to a probed LAN or a
  configured address that is not backing off.
- Settings → Hosts probes the relay's `/version` and shows whether it answers,
  so a broken fallback is visible before it is needed.

The gateway client retains request ownership through cancellation and timeout. An
abandoned request sends `$/cancelRequest` with its original JSON-RPC ID only when
that socket's `daemon/ready` advertised `capabilities.cancelRequest`; connection generations
fence delivery. The gateway decides which requests can be cancelled; non-query
and native passthrough requests ignore cancellation frames.
The local waiter ends immediately and ignores the eventual cancellation response.
`GatewayRequestRecovery` centrally retries only typed retryable capacity errors,
at most three times with 100/200/400 ms exponential backoff and 20% jitter,
within the original request timeout. Those refusals prove work was not admitted,
so retry safety comes from the gateway's error contract, without a client method
list. Cancellation ends recovery. Prefetch and foreground callers share the same
recovery policy, including when a foreground caller joins a warmer-started read.

### Switching routes

`GatewayRouteRace` connects over several routes at once, happy-eyeballs style.
Each attempt opens the WebSocket and waits for the gateway's first frame
(`daemon/ready`), which the receive loop then processes first. The first route
starts at once; the next starts when the previous fails or after its 0.5 s head
start. A reconnect starts the fallback route that connected last together with every
route preferred over it, so a silent LAN or tailnet costs its head start once
instead of at every return to the app; if the fallback wins although a preferred
route works, the idle move below corrects it. The route's handshake timeout bounds the upgrade, and an
upgraded socket gets the request timeout more for its first frame. A gateway
that closes the socket before that frame fails as not ready and leaves the
route's backoff alone; silence and transport errors still count against the
route. The first attempt to answer wins and the rest are cancelled or closed.
Other failures reach `GatewayRoutes` for backoff.

A move between routes connects the new socket while the old one keeps serving,
then closes the old socket, installs and initializes the new one, and finishes
the notification streams without emitting `.disconnected` or counting a
disconnection. The pump sees an unchanged `disconnections` count, skips the
reconnecting report and replays from its cursor, so the glow never flashes red.
A failed installation falls back to an ordinary disconnect. Requests pending on
the old socket fail, since replaying them could repeat a side effect. Frames the
new socket delivers before the pump resubscribes are not seen live; replay
recovers the sequenced ones.

A stalled route hands over the same way. When a ping is outstanding and the
receive loop has waited without a frame for three smoothed round trips (2–4 s,
never under 1.5 round trips; 4 s before the first sample), the client races one
standby connection per unanswered ping (a network path change re-arms it), with
the stalled route last. Time the loop spends processing a frame does not count,
because URLSession delivers no pong while nothing is receiving. The client
hands over only if the old socket is still silent, nothing else replaced the
connection meanwhile, liveness checks are running and no voice call of its
target is active, checked before and after the race: the call's gateway session
belongs to the socket, so the client receives that hold when it is constructed.
An announced large frame suspends this, and the receive deadline still
disconnects when no standby connects.

An idle connection off LAN moves to a preferred route: the routes before it in
`GatewayRoutes.connectionRoutes()`, so a backing-off configured route is not
preferred over the relay. `ChatTargetModel` runs one loop that tries on
connect, foreground, presentation, every turn's end, every network path change
and every 30 s, coalescing triggers while a move is in progress and stopping in the
background. An attempt that finds requests in flight retries after 1 s, so the
move follows the startup reads instead of waiting a full interval.
An attempt first waits for any route learning in flight, so the attempt at
connect sees the LAN and relay routes the new connection is learning. A send or
turn in a conversation on screen blocks a move, because streamed deltas are not
replayed; other agents' turns do not. The client rechecks the model's eligibility
(foreground, no voice call, no running turn on screen) after the race and
before it commits. A move records the route for HTTP
traffic but, unlike a fresh connection, does not clear that route's backoff,
so a route that keeps stalling backs off further instead of flapping.

The connection event carries its route's kind, so the chat model knows which
route carries its gateway connection. On iOS the top-edge glow is green on the
LAN or configured route and blue on the relay, gray while connecting, offline or
restarting on purpose, and orange only when [host availability](#host-availability)
warns; it is never red. Settings → Hosts names the
route: "local network", "relay", or for the configured route "Tailscale" when
its address is a tailnet name or address, otherwise the address itself.

Account requests and diagnostics uploads follow `GatewayRoutes.send`, as does
initial dictation credential delivery. Native speech traffic uses the cached
public router origin directly and does not follow gateway route changes.
An account read that ran before a replaced host's model existed is repeated
once the model is installed.

### Host availability

Each chat target model owns one `HostAvailabilityTracker`, the only place that
decides whether a host is available. It derives one `HostAvailability` value
from three facts: this device's `GatewayConnectivity` (whose `.unreachable`
carries only the typed `GatewayConnectionFailure` cause), the newest cluster
listing in which another connected peer reports the host reachable, and the
host's role. The role comes from `host/info.internalBattery`: a battery means
portable, none means stationary, and an unread value stays unknown and takes the
calm path. The tracker persists the role, the last time this device was
connected and the start of the current unreachable episode (`HostPreferences`),
and counts the tasks that were running when the connection dropped.

- The episode starts at the first failed attempt after a connection and ends
  only when a connection succeeds. The app's own disconnect (backgrounding,
  relaunch) leaves it untouched, so the grace is wall-clock time across sessions.
- A portable or unknown host that stops answering is offline, never a warning.
- A stationary host warns once `HostAvailability.warningGrace` (5 minutes) has
  passed since the episode started. The tracker's single re-evaluation task owns
  that deadline; every change re-derives it, and retirement cancels it for good.
- A peer view counts only if the peer read the host as reachable at least
  `HostAvailability.peerLossDetection` (30 s, above the peer link's keepalive
  detection) after the episode started, and within `HostAvailability.peerFreshness`
  (2 minutes). The tracker first asks the workspace for a cluster refresh once
  that detection margin has passed, then every minute, half the freshness, while
  the host stays unreachable, and only when another host is connected. Then the
  host is unreachable from this device rather than offline.
- Rejected credentials (HTTP 401/403 on the upgrade) are the one cause the user
  can fix; they say so at once with the warning edge. A gateway that closes
  before ready while starting, restarting or at capacity takes the ordinary
  unreachable path and its grace.
- Backgrounding disconnects deliberately, which reads as connecting, not as
  unreachable.

`ChatTargetModel.presentation` applies `HostPresentation`, the one pure rule from
that value, plus the drawer's history read failure, to every surface: the gray
"offline" label on drawer rows, the drawer's warning strip and host status line,
the chat header lines (strip and chat lines share one view, with the connection
detail and Retry behind a tap), the top-edge glow and the reason a held send
gives. Sending to a host that is not connected shows that it is connecting and
tries one connection without waiting out the reconnect backoff; if it fails, the
text stays in the composer with that reason. Editing the draft while it connects
cancels that send, so nothing typed is lost. There is no app-side send queue,
and a message that provably never left the device reads "Not sent", never
"Unconfirmed". The history list defers only when the connection itself failed;
a timeout on a live connection stays a visible history failure. Agent coverage in
the placement picker projects the same value.
Live navigation uploads from the extension and credential enrollment still use
only the configured address.

Launching the app with `RC_GATEWAY_ROUTE=relay` (`SharedGatewayPolicy.forcesRelay`)
restricts every route to the relay once one is known and moves any other
connection onto it, so the relay can be tested from a device on the home
network.

## Agent providers

A public conversation keeps its original host and thread ID. A provider owns
a native thread. The gateway resolves every linked native ID to its public
conversation for new input. The [switching protocol](model-switching.md)
separates the saved selection from the exact execution of each accepted
turn. An automation follows the public address. Switching never starts a
turn or changes a schedule. The identities below describe native execution.

| Provider | Runtime | Thread identity | Shared client contract |
| --- | --- | --- | --- |
| Codex | Managed `codex app-server` | Native app-server thread id | App-server v2 requests and notifications |
| Gemini | Antigravity CLI | Native Antigravity thread ID | Gateway translates native activity into the shared timeline |
| Claude | Warm `claude` stream process per active session, with native login or configured router auth | `claude_`-prefixed id | Gateway translates stream events into the same timeline/turn DTOs |

Codex is the native persistence substrate. Claude is a
second provider owned by the gateway: it keeps Claude's resumable JSONL session
as canonical state and projects output into the same RemoteCoder UI contract.
All Claude sessions use the host-default profile. Native mode uses the user's
unmodified Claude Code login; in explicitly configured router mode, llm-router
owns subscriptions and failover. Startup consolidates retired
provider profiles into their host defaults. `accounts::codex_migration` copies
Codex rollouts, per-thread assets and rows across the pinned state, history,
queue, goals and memories databases; its schema adapter fails closed on drift.
Source homes remain cold copies. The registry is read-only migration input.
`GET /accounts` lists the two defaults and their `retiredCodexAccountIds` and
`retiredClaudeAccountIds`; either retired UUID redirects to the default gateway
at any generation. No enrollment runtime or cross-runtime inventory remains.
[Provider accounts](provider-accounts.md) owns configuration, migration, conflicts,
rollback and redirect removal.
A Claude process lives while it has a turn, a background task or a pending
scheduled wake. Once idle, it stays warm for up to ten minutes, and only the
two most recently idle processes stay warm at once. A retired process resumes
its exact session on the next message. `host-daemon-rs/AGENTS.md` owns the
details.
A new thread specifies its provider. For existing chats, resolve membership
before interpreting any provider-specific ID. A switched chat's header
governs observation and allowed actions, including after switching back.
The exact turn governs inspection, steering, interruption and recovery.

### Gemini inference routes

Gemini uses the same Antigravity CLI and native session on every route.
The gateway stores each Gemini conversation's route selection and a host
default, which starts as Auto and is chosen in Accounts & Usage. An unset
conversation selection uses the host default. Auto uses the signed-in plan while Gemini quota remains,
and otherwise uses llm-router's pinned Auto chain. Google AI credits are
neither read nor shown, because agy's ACP mode never spends them. Unknown
quota gets one bounded refresh, then uses the signed-in plan if still unknown.
A saved router route that disappears fails with that route's identity. The
gateway runs one ACP process per turn and gives it the selected route's GenAI
base URL and exact turn identity. It reuses the router's existing key. The
router pins the actual provider across each turn's inference requests.

The native discovery catalog and router's Auto catalog supply model rows.
The individual route confirms the model before sending. Sessions apply effort
through `thought_level` when offered. Routed sessions read their models from
the `models.list` the gateway writes into agy's config, sized so agy compacts
at the operator's `autoCompactTokens` within each router window. It holds only
the entries agy knows natively, so no entry takes one of agy's placeholder
model slots, which a resumed conversation would otherwise rebind to.
After the process stops, a private router outcome or a bounded read-only
native session check establishes a provider failure. Stored turns carry
`rcInferenceRoute` for route-aware clients, including the actual provider
when the router reports it. Clients do not show it on turns; it is the
evidence of which provider served a turn.

Use `conversation/settings/update` to set or clear route overrides on any
harness. Route changes require an idle conversation. Claude and Codex keep
one override at llm-router, and Antigravity stores the Gemini override with
the thread. The accounts HTTP read supplies route names and budgets from
llm-router and adds the signed-in Gemini plan and quota. The 4.46
protocol still projects a single Neon row with effort and omits the new
metadata until the client opts in.

### Antigravity turn continuity

The Antigravity store owns the planned restart marker for the exact RemoteCoder
turn and native session. SIGTERM cancels the prompt and captures the running
turn once ACP has shown evidence of execution. A replacement opens only that
native session with `session/resume`. A hidden continuation asks Gemini to
inspect prior tool results and workspace state, finish remaining work and leave
uncertain side effects alone. The gateway keeps the same turn id, recorded
inference launch and transcript.
An unproven or refused resume leaves an interrupted turn with a reason. An
explicit job Stop takes precedence over recovery.

Gemini turns use the shared completion alert queue and payload. The ownership,
mute and active-call gates apply to the same conversation id. Child jobs
deliver completion through their parent route. A planned handoff itself sends
no completion alert.

### Steer and fork context notes

These notes add facts the model cannot observe; they contain no instructions and
never become the user's words. The app owns a steer's screen evidence. At send,
`ChatScreenModel` captures the latest rendered assistant text in the running turn
through `ChatMessage.markdownSource(rendered:)`, before any asynchronous message
preparation or save. `SteerContext` keeps at most 600 trailing characters and
removes a partial leading word when a boundary exists, retaining an unbroken tail
otherwise. It records explicitly when no assistant text has
been shown. This is transcript text at send, not a pixel-level reading position
or evidence of attention; it does not track reveal animations or scroll geometry.

The shared Swift/Rust wire key is `remote_coder_steer_context`: one `application`
entry in `turn/steer.additionalContext`, alongside the existing interaction-mode
entry. Codex owns its developer-message projection and changed-value handling.
Claude reads only this key. Antigravity uses the standard app-context envelope
for the steer, then sends a concurrent `session/prompt` on the active ACP worker.
Voice steers originate in gateway handoffs and carry no app screen note.

The gateway owns fork context and builds the same wording for Codex and Claude,
using the source's name, otherwise preview, and cwd. A fork that ends inside a turn
(a Claude item fork, or a Codex `thread/fork` with `lastItemId`) adds that the
task continues in the source and is not to be continued unless the user asks, that files may have changed, and that background agents,
shells and scheduled wakes belong to the source. The shared title is one line,
bounded to 120 characters including an ellipsis when truncated. Only a
client-originated
`thread/fork` gets it; internal title samples do not. For ordinary Codex forks
by thread ID without a model override, the gateway forwards the source's current
model from a metadata-only read when available. The request keeps its connection
and identity, and the response keeps its original bytes. After successful fork
admission and response, the gateway holds that response while its control
connection appends one developer message through `thread/inject_items`. One
three-second deadline covers source read and injection. No turn
starts. An injection/read failure journals `fork_note_failed` and still returns
the original fork response.

A Claude fork's copied transcript receives no new records. Before that transcript
appears atomically, its index owner writes a private pending `.fork-note` beside
its `.minted` record. The supervisor's shared input admission covers turn starts,
agent messages, voice and recovery: under its existing thread/job fences it adds
the pending note to the admitted input, queues it, and deletes the pending file.
Refused input retains the note. A lock-free missing-file check preserves ordinary
input's fast path; only a pending note acquires its index/file transaction.
Admitted unconsumed input includes its optional
`contextNote` in restart capture; absent notes serialize no new field. Empty notes are never added.
The note follows the user's text in a separate stream-json text block wrapped
in the reserved `<remotecoder_note>` envelope, before images. Envelope characters
inside the note are escaped. Live translation, plain and `queued_command` replay,
headers/previews and exact-delivery evidence remove this envelope; conversation
review, title generation and voice context consume those cleaned user items.

A Gemini fork from the latest turn snapshots the closed ACP fork database through
SQLite into a new per-thread store, so changes still in its write-ahead log come
along, and then publishes the display history. The reply has the
same envelope as `thread/resume`, with `forkedFromId` in the thread header.
That fork adds no context note. `agy` cannot cut a session at an earlier turn, so
a fork from any other point becomes a switched chat whose Gemini copy holds only
the stored history up to there. Its next turn starts a session that receives the
history and the note through the ordinary hand-off. A switched chat forks the same
way in every harness it used; [Model switching](model-switching.md#fork) owns that
contract, and its note arrives with each member's first new input.

The reviewed boundary keeps screen capture in the app and provider persistence
in the gateway. Reusing additional context, native injection and the existing
Claude admission/restart owners avoids a second transcript or delivery path.
Claude's pending file is necessary because changing copied provider records
would corrupt their provenance; Codex's response hold ensures the note precedes
the first user input. This depends on the pinned runtime allowing control-side
injection into a just-forked client thread.

## Composer drafts

Uncertain sends remain unconfirmed. Before showing a delivery error, the send
owner asks the existing transcript recovery owner to reread canonical history
and reconcile the exact client message ID. A matching canonical item suppresses
the error; absence from a bounded page never proves rejection. The app never
resends uncertain input automatically. Recovery also covers a shown running turn
that this app observed rather than started.

Unguarded forwarding, gateway responses, marks/questions, unlocked call-state
publications retain the 32-frame queue and wait at most 100 ms for capacity
before dropping a client. Claude stream fanout uses immediate queue admission
to independent per-client writers; a full queue disconnects only that client.
Claude lifecycle/activity is global, while content is sent to each connection's
`conversation/subscriptions/set` threads (up to 64). A successful first set,
including an empty set, opts into filtering, and a replay without a `threadId`
then leaves out the same Claude content, which the reconciling history read
covers when the conversation is opened. Older clients that never set retain
legacy full fanout under `docs/compatibility-register.md`. Guarded control/voice fanout and voice transition notifications use
immediate bounded enqueue/drop. The sole socket writer has 750 ms to flush a
Close with code 1013, or 4012 during a planned restart. `GatewayClient` owns
client liveness, described under *Lifecycle and recovery*. These failures
reconnect the client; they never restart a gateway or agent.

A planned restart is announced with close code 4012 ("gateway restarting"): the
gateway uses it whenever it is draining after SIGTERM, or its recovery journal
records an unfinished runtime transition without an error, which covers the
installer stopping the shared daemon before the cutover. The code lives in the
private range because URLSession reports 1012 and 1013 as 1005 without a
reason. The journal's `error` therefore records only failures; recovery retry
progress goes to the gateway log. A retired-ID WebSocket that arrives while the
gateway stops is accepted and closed with 4012 too. `GatewayClient` treats the
first 4012 since its last connection as the start of a 120 s restart window
(`Timeouts.restartWindow`) that ends at the next connection; later 4012s do not
extend it, so a transition that never finishes stops reading as an update, and
after the window a 4012 reads as an ordinary refusal. A refusal before `daemon/ready` names the
host and the gateway's close reason ("<host> closed the connection: …"); only
a 4012 inside the window reads as restarting. Failed attempts
inside the window blame no route, so the LAN route is not suspended for the
host's downtime, and surface `ClientError.gatewayRestarting`, which the drawer's
automatic list refresh defers instead of recording as an error, as it does a
Codex `providerUnavailable` while the new gateway's Codex starts. Open chats
raise no alert for either. `GatewayClient` announces
`.restarting` and `.disconnected` on its connection events, and the pump hands
them to the chat model's `HostAvailabilityTracker`: `.restarting` turns the edge
glow gray and the drawer's host line into "Updating <host>…" in place of the
error. After the window the usual disconnected presentation returns, even for a
later restart the client never reconnected in between. A reconnect retries a
drawer list whose last refresh failed or was deferred.

Delivery evidence imports only canonical user items with an exact unresolved
local receipt ID. It leaves unrelated transcript metadata, order and coverage
to fenced history reads. Cache-bypassing history reads use independent scheduler
operations, so they cannot join a read started before the send; the scheduler's
existing concurrency limit still applies and other readers are not cancelled.

`ComposerSlashCommand` owns the bounded slash-command catalog and suggestions.
`/compact` runs native context compaction on the exact existing conversation and
host before the workspace's ordinary message/handoff path. It requires known
idle activity and no attachments; it creates no user message or new conversation.
The draft clears only its captured revision after admission acknowledgment.
`ConversationSession` owns transient compaction progress across screen changes:
canonical `contextCompaction` items confirm the result, and the exact turn must
finish before sending resumes. Old history does not confirm a new request.
On uncertain delivery, Refresh reads canonical history and fresh covered activity;
confirmed inactivity allows continuing with an explicitly unconfirmed result,
never a fabricated successful completion. Pending gateway compaction admission
reports unknown activity until its canonical turn is known.

On request, an agent can call `compact_context` to ask the gateway to run the
same native compaction after its exact current turn completes successfully.
The shared tool registry exposes it to new Codex threads and through Claude's
chat runtime's MCP. One in-memory request belongs to the active turn. Claude
authorizes it from a successful root tool result and a verified native session.
Each provider checks the expected completed turn while reserving idle admission.
Competing work takes precedence. The open conversation shows a warning when
the gateway cannot confirm compaction started. A gateway restart or an
unsuccessful turn discards the request. The tool acknowledges the request and
the existing native marker confirms completion.


Each host's `ComposerDraftStore` owns the editable draft cache and an off-main
`ComposerDraftPersistence` actor that opens, fetches and saves SwiftData. A screen
uses a cached draft immediately or keeps its draft unknown until a fenced async
load completes; presentation never waits for store I/O. The actor transfers
prepared values, and one latest-state writer retains dirty revisions until a
successful save. The editable cache holds 32 strong references; live owners may
retain more drafts. Each write prepares at most 16 dirty drafts and carries only
receipts whose draft revision is included or already durable, retaining the rest
for later batches. Retirement closes document edit admission, ends native composition,
detaches native storage and joins accepted edits and dictation receipts before its
final save. `retire()`
returns success only after persistence is released. A failed save retains its dirty
drafts, receipts and persistence actor in the exact target's registry entry; the
existing draft failure control retries that retirement. That target cannot be
replaced until it saves successfully. The affected window presents the existing
draft failure and Retry control in place; other windows and drafts remain usable.
The failure remains visible during retry and from another selected target. Sends, switches and backgrounding await `flush() -> Bool` when
durability is required; the chat model owns which `ComposerDraft` is showing. Ordered text and pasted-text references, plus separate image/file attachments, are editable user data, stored
under `RemoteCoder/hosts/<host UUID>/drafts/` in Application Support with CloudKit
disabled. The iOS 27 Codable attribute stores attachment values; external
storage keeps their payloads separate from ordinary text edits. Drafts are never
subject to transcript-cache eviction. Inline pasted-text chips open a draft-bound
editor. Save replaces only that attachment in the originating draft; an attachment
already removed or sent cannot be restored by a late edit. Sent attachments are
read-only.

`ComposerDocument` owns range edits for typing, paste, dictation, recall, restore
and explicit replacements. Its main-actor attributed buffer is the native
`NSTextStorage` while mounted; NSTextView and UITextView share that storage
through TextKit 2. There is no synchronized second editable draft. A paste is
one object-replacement character carrying its stable ID. Native selection and
deletion treat it as one unit. Mounted editors share the draft's undo manager;
chip insertion, deletion and viewer edits each create one undo group. On iOS, undoing
one puts back the saved draft where it differs, since UIKit does not record every
keystroke that follows an app edit. Final
unmount clears native undo targets and retains a Foundation buffer snapshot.
Paste classification ignores surrounding whitespace for the 1,500-character
threshold, but inline text and chip payloads retain the exact clipboard text,
including indentation, spaces and line endings. Blank pasted-text runs become
ordinary text, preserving their whitespace without creating a sendable chip.
The native view retains its TextKit graph until it is released. Copy and cut
export expanded plain text. Custom
pasteboard or drag formats are outside this slice.

Model edits wait until every mounted editor finishes marked text. Deferred
edits are bounded and cancellable; dictation receipts are written only after
insertion succeeds. Sends and draft moves remain blocked until composition finishes.
Persistence snapshots ordered runs only at the coalesced save or an explicit
flush. The earlier draft text remains a readable rollback fallback. Legacy
strip pastes migrate after the body in strip order. v2 recall restores chips;
v1 recall expands their text.

Composer sizing uses native layout and a capped height. Typing reads only the
changed span and a bounded control prefix; it does not compare the whole draft
or call boundingRect for every edit.

Conversation headers use the same canonical message-text extraction as user
bubbles. Attachment prompts show their caption, first pasted line or known file
name in fallback titles and sidebar previews. Headers prepare raw Codex previews
off the main actor and retain Claude's already-prepared gateway summaries. The
version 4 header cache contains prepared previews and never decodes them again;
older cache projections are discarded because their provenance is ambiguous.

Checkpoints retain the earlier image/file keys so rollback builds can decode them.
Pasted text and host references also have readable text fallbacks for those builds;
the current decoder restores the typed body and attachment order. Inline messages
also persist ordered runs and put expanded text in the old text key. Image bytes are
encoded once. Frozen checkpoints cover both directions against main `9db89687`.

Existing chats use their exact thread ID within that host. Each New Chat is an
unsent draft keyed `new-chat:<UUID>` in its target's store. New Chat keeps the
shown draft when it is empty and otherwise moves to a fresh key, so a long
dictation never blocks another prompt; changing the folder moves the shown
draft rather than starting another. A blank unsent draft is never stored: the
save deletes its record. Each draft keeps its edit time and its `NewChatSetup`
(folder, model, reasoning and Fast, and for Edit as Fork the source thread
and turn to fork after, which the store never changes once set). The screen records it explicitly: when the
user picks a folder, model, reasoning or Fast, when a moved draft adopts its
settings, and while a blank draft follows the defaults. Opening a draft applies
its setup without writing it back, and a defaults change in Settings skips
screens showing a draft with content. One draft is held by at most one screen
per target: opening it in another window moves the first screen to a fresh
draft. The drawer lists unsent drafts above chats, newest first, from
`ComposerDraftStore.unsentDrafts`, a summary list the store refreshes off the
main actor after open and after a save touches a non-thread draft. Discard
hides the draft at once and deletes it after the drawer's undo window, so a
draft survives if the app dies first; it is refused while that target
dictates, and edits that arrive after the deletion are dropped rather than
saved again. `LaunchRestore` records the shown draft
like a conversation, and the primary window reopens it on launch. A conversation's
header is saved with the record each time the scene leaves the foreground, so the
first frame of a launch shows that chat without reading the saved list. That needs
the workspace's models at construction: they exist at once when every configured
host is listed in `accounts.retirement.settled-hosts.v1`, which a retirement
migration without issues writes, and after the migration otherwise. Once its
message is durably submitted, the draft follows the local conversation and
then its server thread and drops its setup. A fork point stays until the
thread exists, so the next send after a failed fork forks again rather than
starting an empty thread. A send clears the composer at
once, and text typed afterwards stays in the draft even if selection changes
during the send. Until the transcript durably holds the message, draft saves
store it ahead of that later text, so a crash loses neither; a failed save
returns it to the composer in the same order.
Async question lifecycle is independent of the transcript window. The host's
`questions` module owns canonical per-slot facts and durable dismissal; the existing
conversation actor owns a revisioned replica and local submission receipts. A history
summary never proves that a question is pending. See [Async questions](async-questions.md)
for the wire contract, epoch fences, recovery and tests.

Question-card replies use the same dispatch path but leave the composer's
unfinished text and attachments intact.

The composer binds directly to the selected draft through its chat model.
`ChatComposerView` follows the iOS editor's focus: focused input keeps the
multiline editor above its actions, while unfocused input folds to one line
beside them, with settings still visible above. Narrow windows and accessibility text sizes
keep the one-line input above its action row so every control still fits. The
Mac retains its multiline layout when focus changes, avoiding transcript movement
during text selection and history navigation. `AnyLayout` preserves the editor's
identity through layout changes. The placeholder stays visible while the editor
is empty, including when focused, at its regular text size. Its leading inset
matches the model name above it in both layouts. The glass surface narrows when
space permits,
reserving room for every action including Stop so activity changes never widen it.
In the inline layout, Stop appears before the attachment control so its arrival
does not move an existing control into the Stop target. One
short, smooth animation follows focus and dictation state; Reduce Motion disables
the resize animation. Dictation uses the compact waveform, while attachments,
questions and notices retain their own rows.
Edits coalesce over two seconds without resetting the delay on every keystroke, with immediate
saves on selection, backgrounding, host retirement, and submission. Load and
save failures are visible and retryable; a failed load disables editing rather
than replacing unread data. Dictation and file imports capture their
originating draft and finish there after navigation.

When the iCloud account has a dictation profile, built-in dictation also uses the
workspace-owned `SharedDictationLibrary` for account-fenced personal settings,
original microphone journaling and immutable result publication. One
library-owned background execution covers sealing, result writes and requested
publication until idle, with cancellation on expiration. Foreground profile
refresh is separate from publication, and SpeechKit retries failed passes itself.
`docs/unified-dictation.md` owns that contract. Draft receipts
remove only the provider recovery copy, never the separate archival original.

Dictation is recorded to SpeechKit's `DictationRecordingStore` while it is
spoken, so a crash, force-quit or failed transcription leaves the audio on disk.
The recording writer owns write failures: a failed append stops saving later
audio, and finishing reports the saved prefix as an incomplete recording, which
stays recoverable.
Dictated text is saved together with a `DictationReceipt` for its recording in
the draft store's SwiftData save, and the recording is discarded only after that
save succeeds. Only a persisted receipt counts: a failed save leaves its receipt
pending in the context, and the recording stays recoverable. A saved recording
without a saved receipt appears as a tile before the
attachments in the composer's attachment strip; tapping it transcribes into the
current draft, and ✕ deletes the audio after confirmation. A recording whose
receipt exists is discarded instead of offered again, and the draft store skips
text whose receipt already exists, so recovered text is never inserted twice.
Receipts expire only by age, after the recordings' own 7-day retention.

### Dictated messages

Dictation produces editable text by default. The synced Experimental setting
Send Dictations as Audio (`transcription.sendAudio`) opts into model audio.
Turning it off also sends unsent clips as text or blocks them if no transcript
exists. It leaves submitted messages, playback and transcription unchanged.

With the setting on, a complete recording eligible for the selected audio route becomes a
playable draft. The native document holds an atomic run and the browser
presents a protected span. Remove discards it from the draft. Convert to text
detaches the audio and makes the transcript editable. On text-only routes
new dictation stays editable. SpeechKit history is independent of playback.
Direct audio includes every speaker, even when Only Mine filters the displayed
transcript. A range can carry both the original clip and the words for Restore
Everyone. File delivery still requires Everyone, an unflagged check or one
speaker label and zero dropped voices. Interrupted captures and drafts without
clips stay text. Restore Everyone replaces the range with text.
A retry can use the recording for direct audio while the capture owner still
knows it completed without interruption. Recovered files alone cannot prove
that the microphone was never interrupted.
For text-bound passages an insertion at either edge stays outside the range. Editing its interior
invalidates the entire passage even if the words are restored. Paste chips
count as one UTF-16 editor position. Copy and recall carry only visible words.

A complete, eligible recording with no recognized words stays in the
draft as `[Audio recording — no transcript]`. This display label never
counts as speech for automatic sending. A known text-only destination or
failed upload leaves the recording in the draft for manual resolution.
After admission, the existing fallback rules still apply if a queued clip
expires or the model changes.

Native drafts reference host-scoped staged files under a shared 100 MiB
budget. The draft save includes the range and receipt before recovery cleanup.
On Send the selected model's `dictationInput` hint (`direct`, `file`, `text`)
and `daemon/ready.capabilities.dictationAudioV1` decide whether to upload.
The [browser](browser-dictation.md) reuses the upload made for transcription.
A missing capability keeps the existing text form.

Playback reuses the host upload. A separate copy would extend retention and
duplicate the audio. The private index holds up to 2,048 sends or 2 MiB,
evicting oldest first. Upload expiry or eviction can end playback earlier.
The `dictation/playback/read` RPC takes either the draft upload ID and SHA-256,
or a thread ID and ordered client IDs from the canonical item. Only a
confirmed standalone recording gets a collapsed transcript. Mixed messages
and older messages without metadata keep the full text. Play fetches the
file through the authenticated download path and verifies its SHA-256.

The submission's ordered `input` is the retry and queue identity. A
`{type: "rcDictation", text, uploadId, sha256}` part carries the escaped
display fragment. With dictations present, concatenate text fields without
adding whitespace. Encode inline pastes and visual context once and append
the file footer once. No user-authored marker can create a recording.
The host checks the upload ID and digest. An expired file uses its text.
A conflicting binding fails admission.

The executing provider chooses one representation per passage. Codex stores
the paired text in harness history, keeping it outside audio requests. It
can restore those words when the model changes or the audio budget is full.
Antigravity supplies numbered paths for the verified file reader, keeps
the display message separate and saves the actual prompt for recovery.
Other providers receive text. The optional user item field
`rcDictationDelivery` describes the initial choice with a zero-based ordinal,
mode (`audio`, `file` or `text`) and optional reason. A file reference alone
does not establish that the model heard the recording.

The text-only completion judge receives display text without audio. Its
request and response bodies stay out of diagnostics for dictated messages.
The title writer uses the original conversation context for a dictated goal
without injecting the alternate transcript into the audio conversation.

### File attachments

Every attachment except pasted text is a file on the host. The Photos library
picker has no selection cap and accepts images and videos; camera photos,
pasted files, dropped images and files shared from other apps join the same
bounded `FileAttachmentImports` queue as deferred imports. `PickedMedia`
imports a file representation, copying the Photos-owned URL before its callback
returns, and the temporary copy is removed after durable staging, so photo and
video bytes never need to be loaded into one `Data` value. Pasted and dropped
images keep their original bytes, preferring a pasteboard type agents read.
Staging passes every file through `AgentImageFiles`, which recognizes photo
formats agents cannot view by their content (HEIF and HEIC, TIFF, camera RAW)
and converts them to a full-resolution JPEG of the same name, so agents can
view, crop and convert every photo with their own tools. Other files, including
icons and other image assets, keep their exact bytes.
Staging runs two files at a time beside four uploads, and each file joins the
draft at its selection position, not when its staging finishes.

Take Photo presents the system camera (`SystemCamera`, a
`UIImagePickerController`) for the current composer draft through
`ComposerPresentations.camera`, one photo per presentation.
`ChatScreenModel.attachCameraPhoto` encodes the photo as a JPEG off the main
actor, saves that file add-only to the camera roll, reporting a failed save
without blocking the attachment, and hands it to `FileAttachmentImports`. It
sends nothing. `AgentPhotoCapture` retains its separate headless contract and
never saves to Photos.

A file picked from Files is first snapshotted into the host's
`RemoteCoder/hosts/<host UUID>/upload-staging/<attachment id>/` by
`UploadStaging` (a coordinated `forUploading` read, so iCloud items download and
folders arrive zipped), because the picker's security scope ends with its
callback while the upload may outlive the view or the process. While the copy
runs the composer shows "Preparing files…" and the send gate counts the file
from the staging ledger (`fileStagings`), because the draft does not hold it
yet. The draft then holds a `ComposerFileAttachment` — named as staged, so a
folder reads `<folder>.zip` — whose placement is `staged` until
`GatewayUploadClient` has streamed the copy into the gateway's resumable
`/uploads/<attachment id>` session and the stored digest matches; the placement
becomes `uploaded` with the host's absolute path,
and the staged copy is removed only once that placement is durably saved
(`ComposerDraftStore.flush()` reports success), since the copy is the only way
back from a persisted `staged` record. Progress and failure are runtime state
on the chat model (`fileUploads`), never persisted: a relaunch or a switch back
to the draft restarts every staged upload, and a failed one offers Retry.

Each attempt asks the gateway for the upload's offset and streams the rest of
the staged copy from there in one request, with a fresh `InputStream` per route
attempt and per URLSession body request; the digest is computed once per staged
copy. A lost connection, a busy or draining gateway or a restart makes the
upload wait without its slot and continue from the gateway's offset after a
jittered backoff, a network path change or the app becoming active. After six
backoffs in a row that confirm no new bytes, only a network change, the app
becoming active or Retry continues it. A relaunch continues
from the same offset because the session is keyed by the attachment id. On iOS,
adding files or tapping Retry also submits one `BGContinuedProcessingTask`
(`ContinuedUploadProcessing`) covering every host's uploads, so they keep
running with system-shown progress after the person leaves the app. When the
system or the person ends it, running uploads pause until the app is active.
URLSession's built-in resumable uploads and background sessions do not fit:
the IETF draft needs `104` interim responses, which hyper cannot send, and an
absolute resume URL that pins the upload to one route, while background
sessions run outside the app, where the pinned LAN trust and the relay's proxy
are unavailable. The gateway's offset protocol keeps every attempt on
`GatewayRoutes.send`, so an upload continues on whichever route works.
Sending is blocked while any file is unfinished, since the prompt names paths
the agent reads immediately. Dispatch serializes each inline paste at its
composed position as `<remotecoder_pasted_text_v2 id="UUID" bytes="N">`, a newline,
the exact UTF-8 payload and a closing tag. The byte length makes literal tags
inside a paste unambiguous. A typed run containing a reserved v1, v2 paste or
v2 literal start marker uses `<remotecoder_literal_text_v2 bytes="N">`, a
newline, its exact UTF-8 text and `</remotecoder_literal_text_v2>` preceded by
a newline. Literal payloads are never parsed as chips, even when they contain
complete valid tags. Other typed runs stay byte-identical. Adjacent typed runs
coalesce only at document snapshot boundaries. `AttachedFilesPromptBlock` follows with absolute
host paths as plain text, the only form a composer attachment reaches the
provider in. The earlier v1 trailing JSON block remains readable for history.

`ChatMessage.attachments` holds immutable text, image and file presentations.
The composer and sent bubbles share compact tile summaries and display-sized
thumbnails prepared by `ImagePreparation`. An image file's composer thumbnail
comes from its staged copy and, once that is gone, from the host through
`HostImagePreviews`, as sent image files always do. Attachment-only messages use
ordinary bubbles. Text opens a selectable reader with Copy; inline images from
history open a full preview, and host paths use `HostFileOpener`.

Both providers' canonical user inputs reconstruct the tiles. Projection memoizes
summaries per user item, independently of streaming assistant updates. The exact
pasted-text envelope restores v1 tiles or v2 inline chips; older unmarked fenced pastes remain
ordinary text. The file block restores paths without inventing byte counts or
digests. Codex image inputs retain inline data or local host paths; Claude's user-item
adapter preserves base64 image blocks in both live and paged history. A provider
image ID without accessible bytes remains explicitly unavailable.
`InlineMessageContent` holds immutable prepared labels and expanded copy text.
Its equality is constant-cost. Sent inline text uses the same native attachment
provider as the composer, with full layout cached by width and typography for a
stable row height. Its typed runs use the shared inline Markdown parser on
`RenderedMessageStore`'s serial actor; the bubble observes only its own prepared
render entry. Chip payloads stay literal, and native selection expands them as
plain text. The worker also prepares expanded display text for menu Copy and
Select Text; Copy as Markdown and Share retain the expanded source.
The gateway's one `prompt_summary` removes only validated
v1/v2 envelopes before history truncation and APNs subtitle formatting. It
expands v2 literal blocks as text and replaces real pastes with `[Pasted text]`.
v2 chip-containing messages use one native selectable text layout with prepared
emphasis, code and links. Ordinary and v1 messages keep their Markdown blocks.
Removing a composer tile, or deleting an unsent draft once its undo window
ends, cancels the upload, deletes the staged copy and discards the bytes the
gateway already received; an already uploaded file stays on the host until the
gateway's 30-day sweep.

### Opening remote files

Explicit Markdown file links, attachment chips, and images, videos and file
links tapped inside HTML visuals use `HostFileOpener` (`UI/Files/`) with the
originating host, conversation and working directory captured at the
tap. It downloads before presenting a single reader
or native Quick Look controller. New taps and conversation changes cancel and
fence pending work. A delayed cancellable status surface shares the completion
banner's placement; rendering a link never downloads its target.

`HostServices.files` owns one `HostFileStore` per physical host, shared
across windows. `GatewayFileDownloadClient` streams the authenticated
`POST /files/download` response to disk through `GatewayRoutes`; this path does
not use an agent turn or Codex filesystem RPC. Immutable file leases keep the
original bytes alive for preview, sharing and export. The persisted cache
revalidates opens and offers an explicitly dated saved copy after a failed
request; it is not an archive of every path ever mentioned in a conversation.

The Markdown reader uses the shared off-main `MarkdownRendering` engine and
accessible `MarkdownBlockView` headings. HTML uses a shared interactive
SwiftUI WebKit viewer with a stable host origin, off-main leased resource reads,
JavaScript, local supporting files and normal network, form and frame behavior.
The viewer uses persistent browser storage, native dialogs, selection, zoom and
Find. Explicit non-HTML file links return to the originating remote directory
through the same opener. Other supported files use Quick Look;
unsupported files retain Save to Files and Share. The complete reference,
lifetime, preview and failure contract is in [Remote files](remote-files.md).

### Inline HTML visuals

The shared agent-tool registry exposes `publish_visual` to Codex through
`dynamicTools` on new threads and to Claude through MCP discovery. The gateway
stores verified blobs and an immutable manifest under its SHA-256 digest.
Outbound projection
adds `rcVisual: {digest, title, marker}` to successful canonical publications.
Clients keep versions in the catalog and place the visual at the matching
standalone marker in the assistant reply. Older publications without a marker
keep their tool position. Tool media remains available as tappable thumbnails.

`ChatWorkspaceModel.htmlVisuals` owns the renderer and shared document cache.
`HostServices.htmlVisualDocuments` is a per-physical-host actor that loads
the manifest and its named files through the host's verified cache.
Legacy HTML versions can still reopen by digest.

`HTMLVisualRenderer` owns app-wide live-page admission, encoded layout snapshots
and memory-only height lookups. `HTMLVisualPresentationCache` owns bounded,
coalesced persistence on its actor; startup loading never gates the transcript.
`HTMLVisualEnvironment` prepares the shared theme once per relevant change.
`HTMLVisualInline` consumes existing transcript visibility and
scene state; focused controls, active pointers and expansion pin through
`TranscriptRowPresentation`. On iPhone, occurrence visibility gates first live
admission only; already-loading/live pages keep their row-scoped lifetime, and
near-viewport preparation remains independent. A live page runs inline JavaScript inside a
nonpersistent, storage-free WebKit sandbox with network access and no
host-file resources. Document prefetch creates
no WebPage. Energy conservation limits automatic pages to one, explicit
interaction stays within the hard three-page cap, and capture pauses while
scrolling or streaming. Intrinsic height belongs to each live occurrence,
including shrinkage, and
Mac logical row estimates reuse cached visual height. The complete publishing,
CSS theme, sandbox, offline, admission and eviction contract is in
[HTML visuals](html-visuals.md).

## History and live state

`ConversationSession` owns one conversation's canonical item records, unresolved
local submissions, page coverage, activity and publication revision. Its
`ConversationState` transitions are synchronous; no state mutation spans an
`await`. The host's `ConversationSessions` registry binds a draft to its server
thread without changing the actor or local conversation identity. Eviction targets
sixteen retained owners and protects owners with live observers or pending
submissions. Explicit presentation refreshes retention order; background lookups
of existing owners do not. Unobserved running conversations are eligible for eviction;
reopening restores their authoritative history and cached presentation. Weak
bindings preserve identity while in-flight operations still reference an evicted
owner. Selection, warming and explicit dispatch acquire sessions. Global activity,
content, replay, token usage and question attention update existing owners only;
they never acquire transcript sessions or refresh retention order. During an
asynchronous opening, live and replayed lifecycle events for an exact conversation
selected by a current screen may complete that selection's normal indexed session
admission. Selection, retirement, task cancellation and the delivering pump's
lifetime fence the admission; scene phase changes preserve a live delivery.
unselected lifecycle events retain the existing-owner path. Streamed deltas continue
direct actor ingestion without additional main-actor work.

That same registry publishes its retained gateway-observed bindings, including externally
held weak owners, to `GatewayClient` as revisioned subscription intent. The
connection keeps one set of at most 64 IDs and one serialized update task.
Initialization, reconnect and reads settle the current subscription attempt.
A successful `conversation/subscriptions/set` acknowledges that exact set;
a rejection or timeout records an explicit failed state without disconnecting
or blocking history/replay. A changed valid intent or reconnect may retry;
reads and unchanged intent never retry a rejected set. Unknown-method codes
(`-32601`, or `-32600` from older dispatch decoders) disable scoped fanout
attempts for that connection until reconnect. Legacy content remains available
under the registered older-gateway compatibility path. Local overflow or
invalid IDs fail before sending and also leave reads available.

A rejected replacement does not replace the gateway's earlier set. The client
never claims the new thread subscribed; authoritative history and the existing
replay/prefix owner recover it. Subscription delivery changes no transcript
retention or prefix authority, and missing live text remains unknown until
history, an authoritative live start/checkpoint or canonical completion proves it.

Global busy state, drawer attention and aggregate Live Activities belong to
`TurnRegistry` and `ConversationActivity`. Question reads publish host-authoritative
counts without requiring transcript owners and merge records into existing owners.
Broker notifications and `ExternalEventRouter` retain completion delivery and
navigation ownership. Voice preparation acquires its exact conversation explicitly.
`HistoryWarmLedger` owns dirty and successful-read coverage for as many threads as
`ConversationHeaderRetention` retains. The warmer processes unsettled eligible
conversations in drawer rank order, with the existing
top-two hot-session policy. History-only completion remains valid while visual
preparation is unavailable; a newly usable preparation context explicitly
requests the missing work from stored tails. A request arriving during an active
pass is retained, and temporary capability loss preserves stronger coverage.
A read covers one exact header revision and the notifications seen since; a
completed warm also covers the HTML visual preparation context (width and
theme). Missing or evicted coverage requires an authoritative read. Monotonic observation
stamps prevent an earlier read from clearing later changes or eviction.
Opening without the retained actor also invalidates read coverage. A restored or
new owner accepts assistant, reasoning and plan deltas only after this owner's
live item start or observation checkpoint establishes a contiguous prefix.
Historical replay cannot establish that prefix: the gateway excludes deltas from
replay. Until a complete item arrives, the known prefix remains visible with the
turn still running.
Restarting the notification pump revokes prefix authority for incomplete items
on retained owners too, because the missed deltas are not replayable.
Claude openings explicitly request active-turn replay for lifecycle and completed
snapshots, after the saved copy is on screen: nothing that waits for the gateway
runs before it. A live-prefix checkpoint requires the separate gateway contract.

One ordered notification pump (`GatewayEventPump`) routes live and replay events into that owner.
Live turn events go from the off-main pump straight to an existing session, and only
turn and item starts and completions then hop to the main actor for busy state,
haptics and history bookkeeping. Each
target's `GatewayEventPump` owns a monotonic gateway notification cursor
(`ReplayProgress` pages the replay); pump restarts replay
after that sequence rather than using a phone-side disconnect timestamp, then
advance the cursor to the replay response's latest sequence after applying the
batch. The bounded `bufferingNewest(512)` stream may drop older stamped frames;
the gateway client finishes that stream after buffered values drain, keeps the
lowest dropped sequence as a replay floor and emits a `historyGap` connection
event, and the restarted pump reads the floor from the client and replays from
just before it.
`turn/start` returns only the turn id; the pump alone ends a turn, and speech of the
final reply belongs to a turn this model dispatched, never to a replayed or foreign one. History and
checkpoint reads merge facts by identity; an absent row in a bounded page does
not delete a local submission. A send is checkpointed before dispatch and keeps
its exact `clientUserMessageId` until canonical delivery reconciles it. Every
delivered send id appears on exactly one canonical item. A Claude transcript
record that combines sends keeps its record UUID as the item id and `clientId`
and names the earlier sends in `mergedClientIds`. The app resolves all of those
ids, replaces any separate live echoes of the earlier sends, and shows the
combined server content in one bubble.
A history read can see a Claude prompt before the gateway opens its turn, and
files it under a different turn id. When the live or replayed item names the
real turn, `ConversationState` moves the prompt and its history entry there.
Lost acknowledgements remain uncertain and never cause an automatic resend.
Completion is applied once per `(thread, turn)` identity; replayed completion
frames therefore cannot repeat the state transition or its side effects.

`ConversationProjection` derives messages and intervening action groups from
ordered item records, splitting after every user or assistant message and
each run of viewed images or individual document. Inside a turn, an
`imageView` or tool `rcMedia` image appends to the pending run. The associated
tool events stay together before it. Other visible events, documents and
narrative rows finish the run. The preceding boundary identifies the group,
while the item ID and original media index distinguish repeated paths.
An open gallery snapshots that order independently of live projection.
It opens as one sheet that switches between the photo and the grid.
Visible `contextCompaction` items split action and photo groups. Within each
turn's loaded items, the transcript omits an explicitly unfinished attempt if a
later compaction follows it. The obsolete start stays in the event history and
creates no divider or scroll anchor. Ordinary activity leaves the attempt
visible. Every completed divider keeps its canonical item identity and
position through later attempts, history paging and checkpoint restores. An
unfinished attempt shows “Compacting context…” with the energy-aware spinner
only when its turn is confirmed active and the loaded window reaches the
newest history. An unresolved attempt with newer history unloaded shows
unconfirmed status. Known failures and interruptions keep their explicit
status. Manual admission shows a provisional divider until its canonical
item arrives.
Refresh remains available whenever manual compaction blocks sending, including
while its completed item awaits the turn outcome. A continuing turn resumes its
Thinking row below the completed divider. The composer has no compaction banner.
A successful compaction-only turn produces no no-reply outcome. There
are no independently mutable content boundaries. Expansion intent is owned by
`ConversationState` and follows canonical activity IDs across newly discovered
message boundaries; closing a section clears its own activity markers. Expanded
activity rows remain siblings, in the iOS scroll-target layout or the Mac native
document, rather than children reparented under a changing group ID. The session
keeps a per-turn projection memo keyed by write stamps, so a streamed delta
re-projects only its own turn. When ordered turn IDs exactly match the loaded
window, the memo tracks each predecessor and the oldest edge per turn. Otherwise
order and membership remain global inputs alongside tail coverage, newest turn
and presentation state.
Concurrent projection returns immutable snapshots carrying owner identity and revision; MainActor accepts
only its selected owner and nondecreasing revisions. Complete UI snapshots may
coalesce, while transport gaps explicitly request history reconciliation.
The session paces publication. Live-only updates (streamed deltas and plan and
diff updates) publish at most once per
`ConversationSession.streamingPublicationInterval` (80 ms); the first after a
quiet interval publishes at once. Every other
change, including completion, failure, questions, sends and history merges,
publishes without waiting for that interval, and consecutive publications stay
at least 16 ms apart. When observers are ready and no publication is pending,
a history merge sends them the same snapshot it returns to the reader. A newer
publication started during projection supersedes that delivery.
Each publication costs the main actor about 6 ms of
SwiftUI transaction work on an iPad Pro, and publishing every delta ran at
about 22 publications a second. The interval caps that at about twelve, at the
cost of streamed text arriving in steps of up to 80 ms.
`RenderedMessageStore` has one serial rendering actor (32 messages per batch),
checks source text and streaming state before publishing, and retains reusable
entries within 2,000 renders/8 MiB of source text in addition to the presented
set. Each `ChatScreenModel` declares its loaded presentation window, including
messages awaiting mounting and incoming snapshots awaiting publication;
`ChatTargetModel` unites those windows across presenting screens. Budget
eviction skips that set, so warming cannot erase a mounted bubble or force
unchanged window messages to reparse. A presented message larger than the
reusable budget stays ready until its screen releases it; released entries
immediately become subject to eviction. Its highlighting LRU holds at most 64
entries and 1 MiB of source, and holds settled code only: an unclosed fence in
a streaming message renders as plain code until it closes or the message
settles.
A previously rendered message stays visible across deltas;
an assistant message without a render uses a blank line, never a raw-Markdown
fallback. Snapshot publication waits at most 50 ms for up to 32 missing
streaming-tail renders and then rechecks owner, thread and revision. The timeout
races a cancellable render-notification stream, not the rendering task itself,
so uncooperative rendering cannot extend the publication deadline.

On iOS, the scroll view appears with its first content. `RecentConversationCache` keeps the last published
presentation and composer settings of the eight most recent conversations:
presentations at publication and background warm-up, settings when a
conversation is left and each conversation's agents model with its last list. The
changes pill reads the cached presentation, so known
subagents and changes pills are present in the switch's first frame. An uncached
agents model has no roster until its first read. Each model coalesces selection,
roster and warmer reads into one cancellable RPC, reuses successful
results within its freshness window (`RemoteCoder/AGENTS.md`), and refreshes
explicitly after actions.
The freshness window only controls reads and never changes UI state on elapsed
time. Coalesced callers share one RPC and its capacity recovery within the
original request deadline, regardless of which surface requested it first.
The automatic probe waits until the tail finishes loading; opening the roster
reads immediately. The last departing caller cancels the shared RPC. Failed
reads preserve earlier agents with their error; unread lists
never become a current No Agents result. Selection requests only newly added
question scopes. A newly bound session without ready question coverage requests
its exact thread, including when an earlier attention read preceded transcript
ownership. Sessions with ready replicas need no binding read; invalidations and
reconnect retain full refresh.
A switch shows that presentation in the same main-actor tick as the identity
change when the latest eight messages already have renders and, on iOS,
the window reaches the tail. Otherwise the opening publication waits
at most 150 ms for those renders, with the same urgent queue reordering and
cancellable deadline as the streaming tail. The session's authoritative
snapshot and settings restore then replace the seed; an empty snapshot does not.
Memory pressure keeps only the visible conversation's entry. The cached presentation
includes the visual catalog so its rows can open before the next snapshot.

Both apps place the complete loaded window as logical geometry and give only the rows
near the viewport a hosting view. On iOS `TranscriptScrollContainer`, a `UIScrollView`,
owns that. Each frame it mounts the missing visible rows, for at most 8 ms while moving,
then the nearest rows inside a runway of 2.5 screens ahead of the motion and one behind,
until the frame has spent 4 ms while moving or 6 ms at rest. Hosts leave one screen beyond the runway; at most 96 exist. Rows
whose message has no prepared render wait for it, and renders are prepared six screens
ahead. SwiftUI's scroll visibility does not follow a UIKit scroll view, so an HTML visual
compares its global frame with the container's. A row counts as visible in the reading
viewport, the part no bar or keyboard covers. None of this waits for scroll rest. While the
overlay drawer moves or stays open, only visible rows mount.

Rows above the reader extend the content into negative coordinates. The first placed
visible row keeps its content coordinate through every insertion, measurement and fold,
and `contentInset.top` opens the range above, so an insertion writes no offset and can
land during a drag or a flick. When the text size, bold text or the width changes every
height, the row keeps the same fraction of itself above the reading edge. One extra screen stays open above an older edge because a
range that grows under a finger already past its end makes the content jump. When an older
page also fills in the turn at the edge, the rows below the filled gap keep their place.

The container asks for the next page while fewer than ten screens, or three seconds at the
current speed, lie ahead of the reader (four screens while conserving energy). A page is
requested, merged and saved without the transcript waiting for its renders or its disk
write. Once the window is half full it pages only towards an edge the reader is scrolling
to, while five screens remain on the opposite side, or within one screen of that edge. The
far side is what `HistoryWindow` evicts, so a resting reader never loses it. Following needs no earlier history and requests none.
A jump to the latest messages cancels an earlier page still on its way, because its answer
would replace them.

Mac receives the complete loaded logical source, bounded by `HistoryWindow`
(2,000 entries/16 MiB, subject to page-granularity retention). Never-measured
rows have explicit bounded estimates; previously measured rows retain their
last height. Only viewport, overscan and active-owner rows acquire SwiftUI hosts.
A fast scroll or a find command can reach any loaded row without waiting for an
incrementally revealed prefix. Idle work stops after preparing nearby rows;
it does not mount or render the full loaded history.

Both platforms prepare message renders before exposing their rows. Mac uses native
visible-point preservation as measurements correct estimated geometry. A cold
jump can show unhosted space until its desired render/measurement is available;
an estimate is never emitted as visible message content. Older pages keep the
stable older-edge identity. On Mac a reader inside the runway may prefetch one batch
while the history window is at most half full (`HistoryWindow.hasRoomToPrefetch`);
after that only a visible edge pages. Speculative pages cannot evict the latest
history. While the drawer covers the transcript (`TargetPresentation.coversTranscript`;
an iPad or Mac sidebar beside it does not), `HistoryEdgeReader` starts no
page: an in-flight page finishes, and edge reads the transcript asks for wait
until it is uncovered. Prefetch resumes once the transcript stays uncovered for 1 s. Native host admission itself never fetches history.

Only user-owned geometry movement leaves following. Tracking without displacement
keeps it; layout changes do not change follow mode. No single automatic update
mounts the whole transcript. An explicit row request prioritizes its own target
and waits for its current measurement before positioning.
The transcript owns viewport and bottom-bar heights. On Mac a retained
destination appears immediately. On a cold switch the viewport can cover the
incoming layout with an inert image of the outgoing clip for up to 120 ms.
The first fully placed visible rows, a replacement switch, an empty result,
a resize or teardown end that handoff. A cold open without a picture or a
longer load shows the system progress indicator. On iOS each conversation has its own
page, a hosting controller owned by `TranscriptPager`. The five chats shown most
recently keep their pages, detached from the window, so a return attaches a
finished view tree instead of building one. A memory warning drops all but the
shown page. A page that changed while it was away updates from its inputs when it
returns. A view outside a window never updates, so a page is kept as it last
drew. `ChatScreenModel` therefore clears a chat and shows the next one in one
transaction: a separate one would draw the old page empty before it leaves. A
left page keeps its mounted rows, so a return mounts none of them again. A
dropped page retires its container, because the row content and environment the
container holds refer back to it.
`TranscriptCrossfade` owns the change of messages. When the destination's page
is at its latest message and its saved rows still match, `leave(for:)` attaches
that page in the frame of the tap, before the switch commits to the models.
`turnBack()` restores the previous page if the switch is then refused. Otherwise
the old messages start to fade and the page changes with the commit. In both
cases a snapshot of the old messages stays underneath and finishes fading when
the new ones arrive, so the screen is never blank between two loaded chats. Only
one live transcript is attached at a time, and the scroll view, header and
composer, which hold glass, never fade.
Send requests animate; find and reveal are instant.

An ordinary iOS switch starts a new visit at the bottom, including a return to
a different host's open chat. Reselecting the visible chat and closing its
drawer keep the visit. A window selecting another host starts the destination
screen’s visit and clears its old row commands, including on notification taps.
The screen owns reading measurements independently of session retention. A draft keeps its
live scroll owner when it gains a session. The view owns follow mode and its
mounted range across loading placeholders. Cached rows and expansion flags
can be reused, but the first frame never targets a previous reading point.
During an ordinary open or a jump to latest, the screen keeps a historical
window available but hides its rows only from the transcript while fetching
the tail. Find, questions and history paging retain the canonical rows. A
failed seek awaiting retry does not hide a subsequent forward page. A failed read
exposes the window with its newer edge for retry. Located search results
admit their targeted window.

The browser resets follow on address changes and tracks content resizing.
On Mac each retained `ConversationSession` owns a bookmark and follow mode.
The recent presentation references its session weakly. Each window registers
its own weak scroll owner, so a switch captures only that window. Mac restores the
canonical row and exact in-row offset through its native index, prioritizing
that row until its current measurement is committed. A bookmark carries native
column, scale and text-layout identity; reconstruction after reflow preserves
its row fraction, and an obsolete offset cannot escape the saved row.

Each session also owns `TranscriptRowPresentations`: code expansion, Mermaid
source, activity detail and question presentation under canonical row identities.
Entries are acquired lazily by rendered rows and retained only within the
prepared history/live row membership. Projection prepares that membership off
the main actor, including collapsed activity rows; unchanged membership reuses
its identity, so publication prunes flags only when rows enter or leave the source.
The session's projection publication retains membership independently of its
revision-fenced per-turn memo. A preparation can skip rebuilding the ID sets
only when the published rows match the memo revision, projection inputs and turn
membership are unchanged, and each rebuilt turn keeps both its user content
and presentation IDs. Otherwise it recomputes membership and compares it
with the published rows. It normalizes overlapping completions off the main actor. Its
monotonic publication revision rejects older results without republishing
membership. A cached switch binds these flags before measuring or restoring
the anchor, so retained expansions contribute their real height. Session eviction
releases the flags. Surface-private adapters own focus/confirmation/diagram pins
and their callbacks. Flag mutation evicts detached roots before notifying
Observation, while another window keeps its live viewport.

The workspace retains at most three inactive Mac surfaces in
`TranscriptSurfaceRetention`, keyed by session position and screen scope.
`AppKitTranscriptViewport` remains in the window and sizes only the active
child. Inactive children are hidden in place and detached from input and
observation. Eviction removes the child from its superview. Closing the
viewport retires its children and releases their retention entries.
An unchanged return takes the native container,
row hosts and stable follow, visibility, code-export and row-projection owners synchronously.
The native presentation retains its projection across detach, so unchanged source
items keep the revision identities used by cheap row-input equality.
It rebinds actions to the current view without replacing or measuring unchanged
roots. Detached surfaces cancel input, native lifecycle observation, timers,
display links and preparation, and release view callbacks. Source and render
publication invalidate their retained surface before applying changed values;
theme changes and memory pressure clear retention. Each surface keeps at most
96 hosts. Live rows, loading history, active compaction, questions,
image/diagram preparation and active interaction
remain outside this retention scope and rebuild from the saved session position.
Releasing the session position also releases its detached native surface.

The Mac visit is keyed by screen scope and `transcriptIdentity`. Its sheets,
history demand and native presentation change together. Rebinding the session
reading owner within a visit keeps the container and restores its bookmark.
On Mac the screen consumes each accepted scroll token once. Search highlighting
survives consumption independently, so a remount cannot replay a send or Find.
On iOS the content
is keyed by the visit’s reading owner. Both change only on
explicit switches (resume, fork, new chat) and never when a draft gains a
session id mid-turn; a switch publishes identity and items in one main-actor
tick. Neither app uses a `LazyVStack`: SwiftUI lazy estimates previously
stranded tall transcripts in blank space. The native containers own estimates, exact
measurements and scroll correction. Each row is a `TranscriptLogicalRow` under its
canonical ID with a separately admitted `TranscriptRowHost`, without a second inner
identity.

The transcript owns the theme accent and the space between items. Native
`rowView` applies `TranscriptRow.contentInsets` once around each content row,
and Mac estimates include those same insets. Expanded thoughts share one
outer inset across the header and events so their connectors stay continuous.
In the browser, `.transcript-content` owns the row gap. Keep local padding
inside the bubble, card or image frame.

`TranscriptRowInputs` gates native root replacement, including fork and Edit as Fork availability,
history-edge status and queued-message Send Now availability. The row factory
runs only on admission or changed inputs/environment; retained roots hold concrete
row content rather than a builder capturing a historical transcript snapshot.
On Mac each root contains `TranscriptRowLayout` with two cached widths. The native
container places admitted rows from cached logical geometry. `TranscriptRowProjection`
memoizes the flat rows for the current items and rejects duplicate identities
with a diagnostic while retaining the last valid projection.
On the Mac, `TranscriptViewport` sizes from the parent's proposal and supplies
no explicit alignment, so window minimum-size queries do not measure rows.
`PreparedAssistantContent` observes only its `RenderedMessageStore` entry through
the store's subscript. Its equatable inputs contain identity and presentation
state, never the raw message, so raw-only snapshots do not rebuild prepared text.
Menus and previews read the render in their own view bodies; user bubbles retain
their raw-text fallback.
The store's dictionary is unobserved and the subscript creates an entry on first
read, so a render, insertion or eviction invalidates only that message's
bubbles; removing an entry clears it first so its reader re-reads. The screen
and drawer must not read the dictionary. On Mac, `TranscriptScrollHalt` forwards Page Up/Down and Home/End
from the composer to native scroll commands. The transcript cancels history
restoration and enters reading mode first; End restores following latest.

Code-block line counts and the highlighted 24-line preview are prepared
by the render worker. An open fence longer than 24 lines shows only its last 24
lines at a fixed height, with the earlier-line count in the footer, and only that
tail becomes attributed text. When the fence closes or the message finishes,
the block follows the loaded rule: blocks over 40 lines fold to the 24-line
preview. Copy, Save and drag always use the full plain code. Horizontal scrolling appears only for overflow,
chosen by `ViewThatFits` during layout using the scaled text's ideal width, with
system indicators on the Mac. Code blocks do not feed measured widths back into
view state. One transcript-owned `TranscriptCodeExportPresenter` captures the
code and suggested filename for Save As; its exporter and failure alert survive
block unmounting. The Mac file-preview sheet uses the same presentation modifier
for its rendered blocks. Code, table and Mermaid cards share the themed content
surface.

Blocks contain prepared attributed strings and their link spans. Settled text
without links goes directly to `Text`. A streamed revision re-splits only
from the start of the previous second-to-last block, when the text before the
previous last block is unchanged, and reuses every earlier block whose source
and kind did not change; any other edit splits the whole message. Lines are
classified by scanning their leading characters: the former per-line Swift
`Regex` literals made splitting a streamed message about forty times slower. Rendered blocks compare by render version rather than content, so
SwiftUI skips a reused block without comparing its attributed text. Only the final live block receives
optimistic inline delimiter closing; escapes, code spans and completed text keep
their literal semantics. Nested unordered list indentation is retained, and
consecutive `>` lines form one quote block of inline Markdown.
Streamed words fade in as they arrive, matching the ChatGPT iOS app's reveal:
each word fades over 0.5 s, successive words start 70 ms apart, and once the
backlog passes 0.3 s the gap shrinks, so the reveal stays under a second behind
the stream (`StreamingRevealSchedule`). The render worker diffs each render
against the previous one (`StreamingArrival`). New characters in paragraphs,
headings, quotes and list items become at most 48 word units per render, and a
new code block, table or Mermaid diagram becomes one block unit; images and
HTML visuals keep their own loading presentation. `RenderedMessageStore` stamps
start times when it publishes (`StreamingReveal`), so the stagger follows what
the reader sees. `InlineMarkdownText` keeps one plain `Text` and uses
its `Text.LayoutKey` during a reveal to map the units'
UTF-16 offsets onto the layout's character indices, which are UTF-16 offsets
that restart at each hard line break and shift after a link chip by the
difference between its label and its source text. The text hosts
one background-colored `CALayer` per word line, and a 30 Hz `CADisplayLink` sets
their eased opacity until the last cover clears; the chat background is a flat
system color. After a fade the cover driver removes its layers and stops its
clock. During a pause in a live reply, keep the same text view until the next
publication. The settlement task still runs for pending word haptics and for
the final render, which returns to plain text after its last fade.
Bubble geometry changes without animation and `contentTransition(.identity)`
keeps text from cross-animating, as in ChatGPT. Only a live render or a stream's
terminal update reveals; loaded history never does. Reduce Motion, energy
conservation, an inactive scene and hidden visuals show text at once. Reading
`Text.Layout` makes SwiftUI lay the paragraph out again with TextKit 2, which is
most of the reveal's main-thread cost.
Earlier designs were removed for their cost: a per-word `TextRenderer` fade
re-resolved and re-measured text on every clock tick; a 0.25-second growth
animation kept a ProMotion iPad at 120 Hz for 84% of a streamed reply; marking
fading words as interpolated `Text` segments added 1.5 s of main-thread time to
a 22-second iPad replay; and per-word `CABasicAnimation` fades held that iPad at
120 Hz for 82–86% of the replay and nearly tripled backboardd CPU, even with an
exact 30 Hz frame-rate range.
On Mac, the mutable last block of a streaming assistant render disables text
selection. A block restores selection when another block follows or the render
settles; a closed code fence is already selectable. Mermaid source enables
selection through its source view.
Tables keep their horizontal scroll owner outside the selection switch. On Mac,
one table subtree reports its content width and caps the scroll viewport to that
width, so a fitting table keeps its intrinsic card width and a wide table scrolls
within the available column. On iOS, `ViewThatFits` skips the fixed table
when the column minima and cell padding already exceed the transcript width.
Otherwise SwiftUI still tests the ideal width at the current text size. The
mutable tail avoids rebuilding its TextKit selection layout on geometry-animation
frames, and completion enables selection within the existing row. Earlier blocks, settled
rows and message actions retain selection and copying through their existing owners.

On iOS a send requests the same animated bottom action as the down arrow,
even when the user has scrolled into history. At scroll rest, it checks the
measured gap once and smoothly closes any remainder. Touching the
moving transcript cancels it. While following, a commit that changes the content's
height also moves the offset to the new end. The transcript reserves no
extra space under the sent turn. The Mac reserves space for a top-aligned send only while it is the
latest turn in that viewport. `TranscriptLayout.tailPadding` counts the gap and
footer so the prompt stays fully visible. Opening a chat without a send shows
preceding context instead of reserving an empty screen below a short reply.

When an iOS drag ends at the tail, the transcript follows immediately. If
the down arrow is visible it stays in reading mode. Between these points,
the viewport stays put until the last row grows or a new row extends the
tail. A window with a newer edge never re-arms following on scroll alone.

Row commands on Mac wait for their mounted target and a positive viewport. On iOS
`reveal` and `showLatest` bring the target within half a screen, mount and measure what
is around it, then animate or place the rest; the destination row stays the still row
until the scroll ends. A target whose row or render has not arrived is awaited: following
ends and the list moves once the row can be measured. User scrolling, another command or
removal of the row releases it.
Find uses centered, immediate positioning; an anchorless timeline request
minimally exposes its header. Newer explicit commands supersede older ones.

Safe areas reach the iOS container as insets, so a growing composer or the keyboard moves
the end of the content without evaluating a row. The jump button appears only when the
last row's end is more than half the unobscured viewport below its reading bottom. It stays
outside `GlassEffectContainer` and is inserted/removed, not hidden with opacity.
`TranscriptPager` keeps the pages of recent chats with the hosts of their last runway, so
a return rebuilds no row.

On Mac `AppKitTranscriptContainer` owns the native scroll/clip/document views,
logical row records and height cache, the bounded host dictionary, rendering
preparation and input/command execution. `ChatTranscriptView` keeps canonical
row construction, history demand and follow policy. The container's lifetime
is the exact host-plus-transcript identity, including a retained detached return.
Each logical row keeps current
inputs, a cached height and small presentation
state. Host eviction releases the graph but retains that record; source eviction
releases both. No host reuse crosses row identities.

The native document keeps a zero frame origin and extends its bounds upward
when history is prepended. The first surviving canonical reading row retains
its exact prior minY; older-edge/group headers and new prefix rows are placed
above it. Later unchanged row frames stay exact, without subtraction/addition
drift at the common row. Interior height changes move only subsequent rows;
last-row growth moves no preceding row. Clip/document conversions own command,
animation, paging, follow, runway and restoration coordinates. The document
and hosts disable autoresizing-mask constraint translation; the document also
disables automatic subview resizing.

Host selection uses one viewport of overscan, retaining existing hosts until
they are two viewports away. Visible rows, a command/animation target, a drawn
reading anchor and pinned presentation/interaction owners take precedence over
the ordinary 96-host capacity. A viewport containing more mandatory rows raises
that bound only enough to keep those rows. Admission prioritizes a command,
then visible rows, then preparation; at most four hosts enter per display frame,
and further admissions stop after 4 ms of synchronous creation/first-layout work.
One slow row can exceed that budget; it cannot be interrupted mid-layout.
A single owned task prepares at most 32 desired message renders. Replacement,
suspension and teardown cancel/fence the task; a new command preempts unrelated
preparation. Native bounds changes and admission work keep the display link
active until the final viewport has been reconciled.

`TranscriptRowPresentation` preserves settled code expansion, timeline detail
expansion, Mermaid source choice and question
expansion/confirmation across host eviction. It is bounded by the loaded logical
source and the message's current block indices. Context-menu previews have no
canonical presentation owner, so a four-block preview cannot prune full-message
choices. Code expansion defaults to false and resets when its prepared streaming
state changes, including across host eviction; streaming code remains non-expandable.
Answer text and question flow remain in `QuestionEditor`. An open
Mermaid viewer, question field/confirmation, native first responder and last
transcript pointer interaction retain their host. The latter is one owner until
the next pointer-down, preserving selection, menus and drags. Image/diagram
resources can reload from their existing caches; transient copy feedback need
not survive host eviction. Source eviction ends these presentation lifetimes.

Logical diff/index construction remains O(N) over the bounded source when its
geometry changes. Ordinary scrolling selects indexed ranges and visits only
the small host set. SwiftUI work belongs to admitted/changed rows; unchanged
roots and layouts are untouched by native frame bookkeeping.

The captured SwiftUI environment crosses into every row. `TranscriptHostEnvironment`
compares zoom, type size, appearance/contrast, display scale, direction/locale,
scene/energy/visibility, accessibility preferences, enabled state, image source
and the theme/export owner identities. A change refreshes admitted roots and
marks offscreen heights as estimates; width changes remeasure admitted rows at
the new centered readable-column width. The shared
observable theme store continues to update its row consumers directly. Rows
inherit the transcript's URL action through that environment: host file links
reach the file opener, and web links use the system action. The bottom bar, jump
button, composer, find and code-export
presenter stay outside row hosts, so unmounting a row cannot dismiss an export.

Row hosts have no tooltips: SwiftUI dynamic tooltip hit testing otherwise walks
hosted content on scroll. The native document binary-searches its index for an
ordinary pointer/cursor hit and enters only that row host. One weak hit result
is cached by document point, indexed host identity, row frame, root revision and
render revision. Reuse requires the result to remain in that host's view hierarchy
and be less than 100 ms old on the monotonic clock; hits never renew its creation
time. Layout of another row does not invalidate the result. Clip-bounds changes
clear it. The local event monitor clears it before application dispatch of wheel,
left/right/other mouse-button down, drag and up, and pressure events. AppKit's
nested event-tracking loops bypass that monitor. Every miss runs the row hosting
view's own hit test, preserving SwiftUI's lazy text interaction views. Repeated
unchanged cursor queries within that age bound reuse the resolved view. Row-local
changes outside those keys may receive a stale cursor answer until expiry;
expiry does not itself schedule a cursor update. Selection, normal
click/menu/drag hit testing and horizontal code/table scrolling stay enabled.
Vertical wheel hit tests stop at the native container/document, including the
first directional event. The local monitor holds the resolved event axis through
synchronous event dispatch even when `NSApplication.currentEvent` has not come
from its queue. Scroll, clip and document classes never override `scrollWheel`;
production leaves responsive scrolling enabled. The diagnostic logs compatibility
for all three. The harness can disable it only for synthetic input's synchronous path.

Each `TranscriptRowHost` reports its fixed-width natural size with a local root
revision. Replaced-root, wrong-width and removed-host callbacks cannot publish
into current geometry. Local Observation updates, image loading and folding
therefore commit height changes without a representable update. Only changed or
width-invalidated hosts receive explicit layout requests. The container retains
one height per logical row, coalesces commit requests, derives the ordered
placements and footer from measured or estimated heights, and validates the index before changing
the document. Invalid, duplicate or unordered placement logs/counts a rejection
and keeps the previous index; it does not crash. There is no SwiftUI document
layout export, synchronized mailbox or native origin anchor. Padding is applied
once in native coordinates: 12 points above the first row, a centered readable
column with 16-point horizontal margins, and the existing footer reservation.
Row heights, tail padding and the footer round upward to backing pixels before
placement. Stable row origins and document extents share that grid, so rebasing
the document above a prepended row cannot round its maximum below the final row.
Zero-width callbacks before a host's first width proposal are unmeasured state.

A content revision changes only for actual logical membership, row inputs,
footer or environment updates. Commands wait for their required logical revision
and their target's current host measurement within 0.5 points of the proposed
width. Measurement acceptance, placement and command readiness use that same
contract; a height cached from a previous host lifetime is insufficient. No unrelated row
must be measured before a find/reveal target can execute. Size callbacks during
a native commit schedule one subsequent pass. `PerfBuild` separates logical row
and mounted-host gauges, mount/unmount and estimate-correction counts, admission
budget deferrals, hit-cache results, and row update/layout/placement spans from
the native commit/index work.

Clip bounds mark a sample dirty; one view-associated display link samples at
most once per display frame and pauses when no work or animation remains. A
binary search and the intersecting rows provide visibility in O(log N + K).
A positive intersection is visible when it covers at least 1% of the smaller
of row height and viewport height; zero-height rows and the bottom sentinel are
excluded. Unhosted and not-yet-placed rows are excluded from emitted visibility.
Only changed membership and height/near-top/bottom/latest thresholds
reach SwiftUI. Exact bounds and the index remain unobserved. The final sample
is published before idle policy runs. `TranscriptVisibility` keeps one observable
visibility flag per mounted row. Its
membership set, scrolling flag and row registry are unobserved; consumers read
only their own row state. Membership changes update
only entering/leaving rows, phase changes update only visible rows, and logical
source eviction prunes the registry. The native index caches the cumulative turn/text budgets
before each row, so the first visible position yields runway policy without
scanning the mounted rows. Ordinary visibility changes do not demand history;
edge membership changes and runway-threshold crossings do.

iOS keeps the reader in place by content coordinates alone and stores no reading
target. `captureReadingPosition` reads one from the index when a fixture or the
performance harness asks for it. Only an interacting scroll
can yield follow to reading or return to follow at the real end.

The Mac container owns restoration and its one-second readiness bound. A
missing logical row or unavailable measured host clears its pending anchor,
keeps the session bookmark and suppresses capture until explicit navigation or
a later return. Successful native restoration still ends only after the saved
row's current measurement is committed; estimate correction remains native.
A retained surface matches a saved point only when canonical row, in-row
offset, viewport fraction and layout identity agree. A bookmark captured in
another window's width therefore resolves its saved fraction in the returning
surface's layout even when both windows captured the same absolute offset.

Mac captures a private visible-point anchor from the current committed index
and current native bounds immediately before replacing geometry. It chooses
an actually drawn, intersecting canonical reading row, or a drawn structural
row when only an edge or header is visible. It stores the point's offset d
within the row, fraction u within the row and fraction v within the viewport.
Same-width commits restore y = r + d - v * H, so text already above an appended
tail does not move when its row grows. Column-width, interface zoom, dynamic
text size, locale and layout-direction changes restore the relative point with
y = r + u * h - v * H. The native owner retains that reflow anchor until the
anchor row's current host measurement reaches the committed index; explicit
navigation or user input cancels it. Both constrain the destination to reachable
bounds. Equal-height and tall rows have no fractional-target singularity.
Prepends use the current drawn point rather than a page-request-time bookmark;
reflow preserves a relative point rather than a semantic text line. Below-reader changes
leave the origin unchanged. If no drawn row survives, the old document viewport
is constrained in the new geometry without inventing a replacement target.
An animation also preserves that document viewport through coordinate-origin
changes before its next explicit motion tick. Retained conversation bookmarks
store row identity and row-relative geometry; document coordinates are recomputed.

Explicit row-command alignment retains y = r + a * h - a * H on both platforms;
an anchorless request minimally exposes its row. A Mac command waits for its
required content revision; a missing target in that committed revision is
discarded. Newer commands and user input supersede pending commands/animations.
Explicit commands take precedence in a commit; following pins the document
endpoint until user-owned bounds displacement takes over. Motionless tracking
retains follow intent while content grows and when the gesture ends. The footer always keeps the status pills' row,
so pills that arrive after a chat has opened move nothing. It is part of document
height, not a second content inset. Outer safe-area chrome already defines the
native viewport. The Mac jump threshold uses the indexed last real row rather
than reserved footer space.

Native live-scroll notifications and a window/bounds-filtered local event monitor
own input provenance. Trackpad phase and momentum are distinct from layout and
programmatic bounds changes; a phase-less wheel burst has one 120 ms idle timer.
That timer detects input rest only, never layout readiness. `TranscriptScrollHalt`
attaches directly to the container; composer and responder paging notify policy
once before moving. Page Up/Down/Home enter reading mode and End requests the
actual latest history. Jump/halt cancels the current animation and drains the
interrupted gesture's remaining momentum; a new physical gesture takes over
immediately. Gesture ownership survives pointer movement outside the transcript
until momentum terminates; a fresh gesture elsewhere is never drained. The first
nonzero observed wheel sample establishes horizontal or vertical direction for
that gesture, including outside the transcript or in another app window; later
direction changes retain its routing. A fresh gesture in any window clears the
previous gesture's ownership and drain state. The
transcript takes ownership only of phased vertical input it accepts inside,
including after an outside start or suspend/resume. Halt drains that owned
gesture's remaining finger and momentum events; unrelated vertical and
horizontal momentum remain with their native targets. The
resolved event axis survives gesture termination until dispatch completes, so
zero terminal samples keep their horizontal or vertical target. Initial zero
samples have no axis and pass through to the view under the pointer.
Animation completion never impersonates user input. Cursor gating,
input monitoring, timers and display-link work stop on disappearance, occlusion
or detach and recover on resume. The native scroll role and existing hosted
controls supply the minimal accessibility surface.

The Mac keeps the existing outer toolbar and safe-area chrome. There is no
AppKit all-edge equivalent of SwiftUI's `.scrollEdgeEffectStyle(.soft)` on this
container; exact soft-edge appearance remains a visual acceptance check rather
than a claimed API equivalence. Native acceptance also covers real 120 Hz wheel
input, prepend stationarity, streaming follow, resizing/zoom, selection and
horizontal overflow. A synthetic harness run with responsive scrolling disabled
is a separate conservative measurement, not real-input acceptance. The bench's
`app` delivery uses global event coordinates, verifies the exact NSEvent window
and dispatches through NSApplication so local monitors run. The harness records
its private CGEvent window field (51) and delivery mode in every report; exact
window resolution remains a required check. Direct `send`
delivery deliberately bypasses that boundary; `queue` remains available for
comparison.

`dev-tools/streaming-motion-report` records luma changes and normalized geometric
jump/snap-back candidates. Deliberate word and block fades can change many frames per
publication, so luma counts are descriptive rather than a publish-count gate.
Regression acceptance requires no unexplained opposite-direction layout jumps
in a stable transcript crop, plus visual checks of intentional motion and
keyboard/jump-button behavior.

Codex rollout JSONL is the canonical conversation record. The rebuildable
app-server projection persists item starts and completions for paginated
threads. `startedAtOrdinal` is the first source position, shared by lifecycle
notifications and item pages; completion never moves the item. Item lifecycle
versions preserve the latest snapshot inside a fork's immutable source prefix.
The item cursor contract is versioned; incompatible old cursors are rejected.
Older completed-only records retain their recorded ordinal as a deterministic
fallback, which does not establish their exact start order.

The iOS history service keeps one thread-wide `HistoryWindow` for both
providers. It reads fifty items per page through descending
`thread/items/list` without `turnId`, and turn metadata through
`thread/turns/list` with `itemsView: notLoaded` until every turn in the window
has its metadata. The window holds one older and one newer cursor: a page's
`nextCursor` continues past its last entry and its `backwardsCursor` reverses
from its first. An absent `startedAtOrdinal` (Claude) keeps page order.
The window's turns keep the window's order. Every other turn goes where the
gateway's `startedAt` puts it, whichever of live events, replay or a checkpoint
delivered it, and one older than the window is not shown. The
oldest turn may be partial and shows only the entries the window covers. A turn
reports that it finished without a reply only when the client holds at least one
of its items and neither edge of the window cuts it.
Steering, intermediate commentary and async questions appear only where their
paged entries place them. The transcript demands older history when the top
edge row becomes visible, or when a reader inside the runway has less than one
batch loaded above the mounted window and the window has room.
The transcript records a pending read only when `HistoryEdgeReader` actually
starts one; while the opening still owns the conversation the reader refuses,
and the transcript demands again when the screen's read target becomes
available rather than retrying on every update.
`HistoryEdgeReader` owns those reads and, after opening, a prefetch of up to
eight pages that stops once 150 rows are loaded or the window is half full. The tail read takes 50 items and later pages up to
100. At 2,000 entries or 16 MiB of measured page data,
eviction is away from the requested edge, so reading older evicts the newest
pages and exposes a newer edge. A page leaves only when the page that then ends
the window can read it again, and never takes more than half the window with it,
so a window without such a cursor stays over its budget. A page a merge changes is measured again before
eviction. A tail splice trims the pages below it, and a trimmed page keeps no
newer cursor, because its old cursor would skip the entries the tail replaced;
it leaves with the tail when eviction drops the tail. A tail read splices onto
the window only while the window reaches the tail, so passive refreshes never
move a reader who is far back. Sending or jumping to the latest from far back
resets the window to the latest history: the stored tail window first, then a
gateway tail read that bypasses the page cache. If that read fails, the error
shows as it does for opening; until one succeeds, even if backgrounding
cancelled it, the next send, jump or reconnect reads the tail again. A reader who scrolls to a newer edge keeps reading: the edge pages
newer and the transcript does not resume following. Each session numbers its
history reads when they start, and a tail or reset read applies only if it
started after the last one applied, so an older read that answers late cannot
replace newer coverage. A `historyCursorInvalid`
error resets the window to the tail, and `-32003` halves the next page. A
failed edge retries after reconnect; the start of the thread shows no row.
Overlapping responses update item content without duplicate presentation, and
a response whose cursor no longer matches the window is dropped. A single
oversized page may display but is not cached. Conversation state retains the
window's turns and its newest 32 known turns, plus active turns and local
submissions, and drops turns older than the window's first turn. While the
window is far back, turns outside it stay hidden until the reader returns to
the tail. Acknowledgement and completion change status without evicting a
recent turn that history has not covered yet. A live item's retention passes to
history only when the window holds an equally new or newer completion; an
unadopted response or older item version cannot release it. Live rows are
bounded per turn to 200 items/4 MiB for both providers, with an explicit reload
edge after eviction that re-reads the tail. Only a tail read clears that edge; a
directional page does not. Unique local records and unresolved
submissions are protected. Encoded bytes bound retained payload, not decoded
heap usage. A streamed delta that starts an item on a known turn re-checks
only that turn's live bound; a delta that only grows an item defers the byte
bound to the turn's next item or lifecycle event. Turn retention runs on
lifecycle events, new turns and merges. The
window stores its derived turns, so reading them during streaming costs
nothing.

`HistoryPageCache` owns a 16 MiB memory/64 MiB atomic disk LRU keyed by host,
thread revision, native method, direction and cursor. The native-v5 cache
stores original fetch times and rejects a cache replacement from a read started
before the retained entry. Coalesced callers retain their underlying operation's
start time. The order stamp stays with bounded memory/disk-index entries for this
process; it is not persisted across launches. Materialized tails use the earliest
read start in the snapshot and the same atomic publication fence. A separate
materialized tail window survives
paging away and opens a conversation from disk before the gateway answers. `ConversationCheckpointStore` owns
versioned transactional SQLite checkpoints under the host's `conversations-v1`
directory. The 64 MiB history target evicts only rebuildable records; local
records, attachments and protected recovery bytes have a separate 512 MiB
admission cap per host. Cold indexing decodes stored content off the
main actor to establish protection. Unreadable sources stay protected and move
to recovery before replacement. A session
coalesces notification-driven changes into one save per second, or per five
seconds while a turn is active. Sends, acknowledgements and turn completion
save at once; backgrounding and eviction flush. The retired
timeline cache is read once for migration and retained for rollback, never
written. Invalidation generations reject late writes from retired owners.

`HistoryReadScheduler` joins identical reads, prioritizes foreground work,
and permits two concurrent reads per host, at most one speculative. Pages
within one cursor chain remain sequential. Codex and Claude list reads overlap and report failures separately,
retaining cached sessions when a provider is unavailable. Warming covers at
most two candidates and is disabled on expensive/constrained paths, in Low
Power Mode, and during voice/foreground history work.

Conversation-list discovery keeps one continuation per provider. Recent reads
stop after twenty pages per provider with explicit incomplete coverage. Older
and search actions alternate providers and read one page of 200 rows at a time;
the browsed page outranks every unprotected, unpinned row, so its roots are
admitted before the cursor advances. Recent coverage leaves an unconsumed
provider at not-loaded if admission dropped eligible rows.

Incremental refresh preserves in-progress browsing and its admission priority;
an explicit manual refresh (pull-to-refresh or Refresh) resets it. An exhausted
provider reopens when fresh partial coverage proves there is more. Older history
is an explicit action: the footer's one Load Older Chats loads the next page on
every target that has one. [Conversation search](#conversation-search) never
pages this window; it asks the configured search catalogs. List reads never resume
threads or fetch transcripts. Retained exact ancestry is inherited before
classification, and only unresolved retained headers rotate through retries.
Selection and screen membership update protected headers synchronously. Exact
missing-header recovery declines results superseded by another header admission
or mutation. Target retirement synchronously fences list/header/project reads
before asynchronous socket teardown, including drawer-owned tasks; the marks
writer has a separate owner.

ConversationList lives in Core/Conversations/History and is compiled from the
same source by both apps and Core tests. Each configured execution target owns
one exact-host ConversationHeaderStore, with one cached and one persisted
snapshot rather than a global host-key map. Target retirement closes store write
admission before its replacement can load the same file. Store construction does
no filesystem I/O; the actor creates its directory on save. Project resolution
reads only the current admitted window. A result generation advances on
directory-admission changes and on each new resolution, fencing late project
replies after readmission or a newer read. Removing a header passes through
that same admission owner. Superseded identities remain
unloaded until an ordinary resolution reads them again.

ConversationList captures each immutable header-save snapshot and its monotonic
revision before suspension. ConversationHeaderStore accepts newer revisions,
allows an identical retry, and rejects older or conflicting same-revision saves.
The loaded revision seeds the next caller sequence. Schema-3 files without that
additive key start at revision zero. Unchanged-header saves still skip disk I/O;
the in-memory accepted revision advances even when the file revision does not.

Reconnect/foreground reads check the header and re-read the tail, bypassing the
page cache when a stream gap dirtied the thread. A history read merges only
into the conversation session it read from, so a read that outlives an
invalidation cannot repopulate the replacement. JSON decoding, hashing, rendering and checkpoint encoding
run outside the state and UI actors. Activity comes from runtime observations,
never persisted history. The app applies each pushed
`daemon/activeTurns/changed` snapshot and reads the inventory once after every
connection (after replay), on foreground, when the drawer opens and after a
stream gap. One read runs at a time; a request made during it runs one more read
afterwards, so every request is answered by a read that started after it. It
keeps the highest
revision it has applied and drops older snapshots, so a slow read cannot undo
a newer push. A turn clears only after it has stayed missing across
observations at least one second apart; the first missing observation schedules
one confirming read. A read's observation time is when it was sent, so a read
already in flight cannot confirm early. A failed read keeps the last applied
snapshot and retries with backoff (2 s, doubling to 30 s). One scheduled read
exists at a time, and an earlier one replaces a later one. A background
disconnect cancels both reads, and no read starts while the app is backgrounded
unless Voice Mode keeps the socket. Losing the connection makes activity
unknown until the next read. Completed turns the app has already applied are
treated as absent from every snapshot. When the set of active
threads changes, only newly added threads get a question read; the rest follow
`conversation/questions/changed`. Required notifications
remain enabled.

Forking a bubble uses its canonical turn identity, or its canonical item
identity inside that turn on a host that advertises item forks for the
conversation's provider (for a switched chat, Gemini's flag, the last one
gateways gained), and never reads the full thread or falls back to a
different fork boundary. Edit as Fork forks through
the canonical id of the turn before the edited message, taken from the loaded
history window's order or, for a live turn after a window that reaches the tail,
from the conversation's turn order, which notification-gap recovery keeps
contiguous. An unloaded, aliased, unfinished or unknown previous turn offers no
edit. A send that created a thread has `TranscriptRecovery` reconcile that
thread's tail: a fork once its turn is accepted, which shows its inherited
turns, and a new thread once its first turn completes, since its history is
not written before. Either way the conversation gains its history window. A fork's origin comes from
`forkedFromId` on the `thread/read` the app already makes when it opens a
conversation (and on fork responses); list rows never carry it, so the header
cache retains a known origin across list refreshes and an absent one stays
unknown. History rows with a known origin offer **Open Parent Chat**. An unsent
fork draft offers the same source above the composer until it is sent.
Browsing does not resume a
thread. Both providers page history with the same app-server v2
`thread/turns/list` and `thread/items/list`; the gateway answers them for
Claude threads with Codex's wire shape, cursor semantics and error codes. Token
usage arrives only as `thread/tokenUsage/updated`: Codex's app-server replays
it to the connection that sent `thread/resume`, right after the response, when
the resume includes turns or the thread has paginated history; the gateway
sends the same replay after every Claude `thread/resume`. There is no separate
history or usage read. The conversation checkpoint remembers the last usage with
its turn id and shows it on open only after a fresh gateway tail read shows that
turn as the thread's newest and no longer running. A tail served even partly
from the page cache, or the stored tail window, does not count, and replaces any
earlier verification when it applies. Any newer turn, including one from another
device, a running turn, or a window not yet verified by the gateway leaves usage
unknown until a resume or a turn reports it.

### Device tools

Both providers use the same registry. Codex declarations are persisted at
`thread/start`; older threads need a new conversation for `take_photo`. Claude
uses the runtime's MCP token and current active turn. Codex copies of a tool call
join one `(threadId, callId)` execution, with 60-second completed tombstones.

`DeviceTools` records the authenticated installation behind the latest
admitted `turn/start`, `turn/steer`, `claude/message`, queue add, or voice input
from the call owner. Internal delivery keeps it; operator input and an
explicitly empty `device/tools/declare` clear it. Every app connection declares after initialize:
the iPhone names supported tools and the Mac sends an empty list. Drivers are
bounded and disappear on gateway restart. An unknown driver differs from an
explicitly cleared driver; refused inputs leave the previous driver intact.

The gateway sends `device/tool/invoke` to the newest live connection that
supports that tool/version. The same connection answers `device/tool/result`.
Operations are bounded to one per installation and eight per gateway, with a
60-second deadline. Turn completion cancels pending work and sends
`device/tool/cancel`. A disconnect or deadline after invoke leaves capture
unknown. Late and foreign-connection results return `accepted:false`. Matched
invalid results fail the operation immediately. Accepted results remain
authoritative when the deadline, disconnect or turn end arrives afterwards.

Successful device content contains exactly one JPEG per capture, back then
front for both, and no text. Upload failures use `detail`; the gateway adds
camera, lens, dimensions and save information to the model result.
The model receives inline JPEGs; journals keep only image counts and encoded
byte sizes. A successful result can name uploaded originals. `UploadStore`
verifies the completed canonical path, size and SHA-256 and moves each original
without replacement to `~/Pictures/RemoteCoder/YYYY-MM-DD/HHMMSS-camera-lens.jpg`
using host local time and numeric collision suffixes. A failed save still returns
the image and its save failure. Only an accepted operation can name originals.

App-facing tool-call items replace inline MCP image `data`, tool-surface
screenshot `url`, and dynamic-tool `inputImage.imageUrl` with `""` plus a sibling
`rcImageOmitted: {mimeType, omittedBytes}`, where `omittedBytes` counts UTF-8 bytes
of the replaced encoded string; nested MCP JSON-text results follow the same
contract. An `imageView` item's `imageUrl` follows the same contract, and a
Codex `imageView`'s `savedPath`, the runtime's immutable snapshot of the image
the model received, is listed under `rcMedia` without a copy.
Compaction precedes page-size checks and replay storage; internal consumers
retain original items, and user attachments and non-data URLs stay unchanged.

### Tool media

The same compaction keeps what it removes from MCP image content,
dynamic-tool `inputImage` data URLs and an `imageView`'s `imageUrl` (the image
the model received, which the app shows instead of the file at the item's
path): `ToolMediaStore`
(`host-daemon-rs/src/storage/tool_media.rs`) writes each PNG, JPEG, GIF, WebP or
PDF of at most 32 MiB once as a read-only `~/.remote-coder/tool-media/<sha256>.<ext>`,
and the item gains `rcMedia: [{path, mimeType}]`. The Claude translator emits a
tool result's base64 images in those same item shapes, and a PDF `Read` as
`rcMedia` naming the original file. One frame is one admission, run on the
blocking pool under the store's single permit before the frame is forwarded:
existing copies only refresh their modification time, and new ones run retention once, evicting
the oldest copies outside the frame beyond 512 MiB or 4,096 files. Copies from
Codex and Claude history are rebuildable, so a later read of the same history
writes an evicted copy again. Antigravity stores its copy of a viewed image
once, at the tool's completion, because ACP carries no pixels; an evicted copy
reads as missing.
A failed admission is logged and leaves the item's paths, which the app then
reports as missing files. A gateway without a state directory (tests) strips
media without keeping it.

#### Bytes on the wire

The client leg offers `permessage-deflate` with context takeover
(`gateway/client_socket.rs`), so every client that asks for it, shipped apps
included, gets compressed frames. The loopback legs to Codex and the browser
bridge stay uncompressed; the bridge compresses towards the browser.

A repeated read costs what changed. The app names the reads that repeat
(`ReplyKey`), keeps the last result of each with its chunk table in memory, at
most 8 MB per host, and sends that table back as `rcBase`. The gateway
(`gateway/transport/replies.rs`) keeps no result: it cuts the new result into
content-defined chunks of about 4 KB, and where the table already names a chunk
the reply says which bytes to copy instead of carrying them. `rcChunks` is the
opaque table for the next read. Results under 2 KB, errors and clients without
`rcBase` are untouched, and a table from any older result stays valid because
chunks match by content. `daemon/ready` advertises `replyDeltas`. The simpler
answer, "unchanged" for an identical result, would resend a whole list for one
changed row.

Both WebSocket legs explicitly permit 32 MiB frames and assembled messages.
A decoded native page over 24 MiB returns request-local RPC error `-32003`,
leaving the socket usable; the phone reduces the count down to one item.
Native history responses reach the page decoder as wire bytes;
JSON parsing runs off the connection actor. Pending gateway history correlations
expire after two minutes if no response arrives. An upstream frame/message over 32 MiB produces `daemon/transportError`
(`messageTooLarge`, actual/limit bytes, nonretryable) before close 1009, bounded
by a two-second flush deadline. Unchanged oversized reads do not automatically
refetch on reconciliation; explicit user reads can retry. A single item larger
than the transport ceiling remains an explicit limitation.

Claude history is projected by `host-daemon-rs/src/providers/claude/history.rs`, shared
by list, read, and resume. Its activity date is the newest timestamped main
conversation message or tool result. Metadata writes, injected context, and
subagent records do not advance it. The gateway scans every candidate before
sorting and limiting results, with stable session-id ordering for tied dates.
Filesystem identity, size, modification time, and change time only invalidate
the in-memory header cache. Changed files are reread because Claude can rewrite
and truncate transcripts; incomplete trailing records wait for the next read.
Filesystem work runs on blocking workers outside the header-owner mutex.
Concurrent full scans coalesce into one worker with at most 64 waiting readers.
Single-header reads snapshot one cached entry, read independently, then merge
under an identity fence. A completed full scan merges under a generation fence
and preserves headers changed by concurrent reads. The changed-path set is
bounded by the header cache's 8,192-entry limit. Overflow discards that scan's
cache changes while retaining its response. Four pagination workers have a
separate permit budget, retained by each blocking closure after caller
cancellation, so repeated cancelled searches cannot retain unbounded snapshots.

Warm Claude settings reads clone the runtime owner's latest snapshot under its
short state lock. They never wait for lifecycle mutations or send a control
request. Missing readback keeps model and effort unknown while the header and
current turn status remain readable.

For Claude, `host-daemon-rs/src/providers/claude/conversation_index.rs` durably records first positions,
actual gateway turn IDs and client IDs before advertising them. Provider text
and tool results remain in the CLI session file; only synthetic reasoning/plan
items carry presentation content in the index. Replayed user UUIDs and provider
message/block IDs join live output with file history. The projection
(`src/providers/claude/projection.rs`) regroups steering under the actual turn, attaches late
tool results by tool ID and orders indexed items by their first position. It
keeps byte spans rather than content and reads only a page's records, and one
32 MiB LRU keyed by session file revision, index revision and active turn keeps
paging from re-parsing the session.
Index appends are serialized per thread and synced before acknowledgement;
partial trailing writes are ignored by readers and repaired before append.
Legacy sessions without these observations retain their provider-file order.

Live notifications are authoritative while a turn runs. The gateway's
`daemon/activeTurns` reconciles local work with the app-server's exact active
inventory and returns `activeTurns` plus `coverage {codex, claude}`, under the notification
history's `epoch` and a `revision` that increases by one with every change; the gateway
seeds it from wall-clock milliseconds at its first publish, and a client compares
revisions only within one epoch. A gateway-owned turn carries `startedAtSequence`, and a Claude
replay for it starts there. The list is authoritative only for a provider whose
coverage is true. Agent grouping has separate `agentOwnersCoverage`:
`unavailable` merges positive incoming links over `TurnRegistry`'s last known
grouping, while `complete` replaces it, including an empty map. Relationships
alone never prove activity: `ConversationActivity` derives parent work from
current child execution coverage, retains unknown child activity as unknown,
and excludes idle children from parent activity while keeping their grouping.
Older gateways omit this field and retain
their complete-snapshot semantics. The app agent lists refresh when the
snapshot's children of a conversation change. The
gateway pushes each change as `daemon/activeTurns/changed` with the same
payload. Each read assembles current gateway and app-server state under short
critical sections, so a read after Stop sees the committed turn state. The
publisher refreshes external activity, ancestry and durable recovery coverage
in a separate owned task; no discovery or filesystem I/O holds the publication
lock. Discovery has a five-second bound, ownership two seconds and recovery
coverage one second. Ownership timeouts keep the previous observation without
refreshing its timestamp. A completed partial observation refreshes its positive
owner links even when other threads remain unresolved. `agentOwnersCoverage` is `complete` only while the latest
ownership observation succeeded, remains fresh and covers current active/working
threads; initial, failed, timed-out
and expired coverage is `unavailable`. An absent map entry proves roothood only
with complete coverage. Unverified or 30-second-old optional coverage is unknown.
The authenticated health summary exposes the corresponding `activeTurnCount` and
`activeTurnInventoryAvailable`; a zero count proves idleness only when that
availability flag is true.

Queued messages share one wire contract (`thread/queue/*`) and one scheduler per
thread: the oldest message starts as its own turn when the running one
completes or fails. After an interrupt, the client that stopped the turn can
continue with the first queued message through `thread/queue/start`. A bare
interrupt leaves the queue paused. On Codex threads Codex's durable native queue is that
scheduler; the gateway governs the add, start and delete mutations like other
new work and keeps a bounded durable lease of the messages it queued, so a
successor turn is attributed by its `clientUserMessageId`, never by position,
and is reported through the same journal, APNs and Live Activity path while the
app is away. On `claude_` threads the gateway owns the queue (`QueuedMessages`
beside the thread's identity index) and its drain owner starts each head
through the ordinary `turn/start` admission and capture path, so the same
attribution and reporting apply; `host/info.claudeQueue` advertises it once the
drain owner can run. Each thread's drain waits only for that thread's restart
recovery, and an entry whose input was written is settled from the session
transcript, never requeued blindly. Gemini uses the same gateway handlers and
drain permits through its own adapter. It stores queue entries separately from
restart continuation and starts them with the same voice context and conversation
links as direct turns. Send Now records the calling device as turn driver.
`thread/queue/changed` is stored like other thread notifications; clients read
`thread/queue/list` after it, on reconnect and after relaunch. The app edits a
queued message with `thread/queue/delete` alone, saving the text to the draft
before dropping its write-ahead receipt, so the providers need no update or
reorder RPC.
`host-daemon-rs/AGENTS.md` (*Gateway RPCs*, *Claude provider* and *Antigravity provider*)
owns the contract.

Conversation agent inspection preserves collected native headers when optional
execution enrichment is incomplete. External jobs and exact ancestry come from
the gateway's `JobOwner`; no launcher process or duplicate ancestry index sits
on the read path. [`docs/conversation-agents.md`](conversation-agents.md) owns
view bounds and coverage; [`docs/delegated-jobs.md`](delegated-jobs.md) owns
execution, recovery, completion and caller identity.

`daemon/activeTurns` also returns `externalActivity`, a separate inventory for sessions
outside the gateway, from the publisher's latest background refresh. Gateway
turn events still publish while that refresh is blocked. Claude ownership comes from `claude agents
--json`; transcript turn boundaries supplement missing or stale native status.
Standalone Codex ownership comes from writable rollout descriptors held by a
Codex process other than the managed app-server, paired with that process's
start time. An unfinished turn predating its owner cannot count as working.
Completed records, interrupt markers, and absent live owners clear activity;
file modification times and process existence alone never prove work.

External activity reduces bounded complete-record tails to the latest turn
boundary, caches unchanged file revisions, and reports unknown on incomplete
reads or missing boundaries. A long Codex turn can move its start outside the
8 MiB tail; it stays unknown until a boundary is visible again.
There is no inactivity timeout for a live owner. Provider coverage failures
preserve unknown state, while an available empty inventory clears it. This
observer never creates turn ids or participates in steering, notifications,
Live Activities, recovery, or restart decisions. Its one authority is
ownership: an entry whose `owner` is `client` names another process holding
the session, and the gateway refuses to resume that session until
`conversation/takeOver` has stopped it (`host-daemon-rs/AGENTS.md`).

Activity arrives over the model's gateway connection, so a hidden model learns
about it only while it stays connected: with a running turn, a voice call or an
open drawer. The history drawer shows a readable Working/Needs input/Checking
status badge. In the composer, managed work uses a spinner in the existing
44-point send control (static dots with Reduce Motion), so starting work does
not add a row or change the composer's height. Typing restores the send arrow
and labels the action as steering; detailed activity stays in the timeline.
On a running Codex turn, long-pressing that arrow offers Steer or Queue. Queue
adds the message to Codex's server-owned thread queue, which starts it as its
own turn after the running one completes or fails and pauses after an
interrupt; the app only mirrors that queue's membership for its own messages.
A known running turn adds a Stop control left of the voice, mic and send
controls, which never move; it sends `turn/interrupt` for that exact thread
and turn and waits for the turn's own completion rather than clearing it
locally. The gateway's Stop also ends the turn's running subagents or its
pending resume, and a Stop that cannot take effect everywhere fails visibly on
that conversation.
The composer retains the status badge and explanation when sending is blocked.
A session held open by another client, idle or working, replaces the text field
and its controls with one lock panel (`ComposerTakeOverPanel`): a dark
pane, like the recording bar, holding three accent dots that wave while the
other client works and breathe while it only holds the session, a few words
naming that state, and an accent lock where send sits.
Tapping anywhere on it confirms, then takes the session over; the lock opens
while the other process stops, and the field returns focused. Existing sessions with ownerless external work or unknown
provider coverage block fresh text, queued turns, and Voice Mode until their
status is available and idle. Exact managed turns still permit steering.
Native inventory reads run outside the client's serial request pump, so a slow
probe does not delay steering or interruption.

The iOS app persists bounded headers, transcripts, timelines, model metadata,
and voice-only history for fast reopening. Those caches improve presentation;
they never replace provider-owned history.
Quiet automatic history refreshes retain unchanged header arrays and do not
publish loading transitions. `HistoryRefreshTiming` keeps a 15-second prefix
poll while the drawer is open and a full recent-window safety read every five
minutes. `GatewayNotificationRouting` decodes `thread/started` and
`thread/status/changed` off-main; `ChatTargetModel` routes these, turn lifecycle,
name/settings changes, unarchives and history invalidations into
`ConversationList`'s quiet refresh. Bursts coalesce for 250 ms with one pending
request; a change during a read requires a subsequent read. Managed unarchives
bypass the prefix shortcut. Connect/reconnect marks the list stale; it reads
the full recent window immediately only with an open drawer or a failed/deferred
refresh to recover. Otherwise the next drawer opening reads it. Closing the
drawer, backgrounding or retirement cancels pending event refreshes.

`GatewayHistoryService` probes one recent header per provider and stops an
incremental read at the first identical page, comparing ordered classified
headers, completion coverage and whether more history is known. A changed probe
continues with the ordinary page size. The comparison snapshot retains at most
4,000 headers per provider, fenced by read revision and the service invalidation
epoch. A cancelled list refresh invalidates comparison coverage, including any
provider result that finished before the aggregate was cancelled. Previews keep
`ConversationHeader`'s 512-character bound. An unchanged first page from both
providers skips the list merge, array replacement and
header save when there is no new retained ancestry or pending local history.
Manual reads and the five-minute safety read bypass this stop; older browsing
keeps its own continuation. External CLI/file writers are not guaranteed to emit managed
notifications. In particular, a standalone Codex CLI rename does not advance
`updated_at`: an old thread's rename, external archive or another change that
does not move recency within the ordinary recent window may therefore appear
at the next full safety read, about five minutes while the drawer remains open.
This replaces the former fifteen-second full-read bound for those changes.

The native history caller sends `boundedPreview: true` on Codex `thread/list`,
including the prefix poll and five-minute safety read. The gateway translation
layer cuts plain outgoing previews longer than 2,048 extended grapheme clusters
at a grapheme boundary, without an ellipsis. Previews containing a RemoteCoder
prompt marker (`remotecoder_`) or the attached-files header line pass through
whole, preserving length-prefixed paste blocks, legacy paste suffixes, literal
blocks and attachment footers. Marker constants remain owned by
`prompt_summary`; the list path does not parse or prepare prompts.

The gateway consumes the parameter before forwarding to Codex. Provider
headers, caches, persisted metadata and full reads retain their current
previews; no second cache is maintained. Without the opt-in, responses retain
their existing bytes and behavior for the web client, older apps, internal
callers and agent tools. Older gateways may ignore the opt-in and return full
previews, which the native decoder still accepts.

`UserMessageText` remains the native prompt-preparation owner, followed by
`ConversationHeader`'s 512-character display limit. Native callers do not need
to distinguish full from cut previews, so the response adds no truncation flag
and callers must not infer truncation from length.

A retained delegated header's `updatedAt`-only change keeps its prior header
when every other field is identical. Delegated rows are hidden and the drawer
does not warm them; parent indicators derive from `ConversationActivity` and
`agentOwners`. Root timestamps and every meaningful child field remain
authoritative for retention, pruning, warming and offline reopening. The header
store format remains version 4. The header store compares against its last
persisted headers before encoding; refresh timestamps stay in memory until a
header write also persists them, so a relaunch can trigger an extra refresh.
The header window holds at most 1,024 root conversations. Delegated agent
threads never appear in the drawer, so the window admits one only while it is
protected: visible, live or asking a question. Launch restores the saved window
as saved, before protection is known, so an open child still reopens offline. Their spawn prompts once filled
the window and evicted older pins on every refresh. Previews keep at most 512
characters (`ConversationHeader.previewCharacterLimit`), which bounds every row
without a separate byte budget; search matches that prefix. Protected threads
have priority, followed by pins, the browsed page and recent rows, so neither a
refresh nor older discovery can evict a pin. The current page's priority
survives background pin recovery until a later discovery admits a new page.
`ConversationList` applies the policy; the store applies the same count bound
when it loads a file and during migration, which adopts only root conversations.
A discarded-coverage marker survives relaunch and clears only after a
successful complete recent read that fits.
Missing pins retain their exact-address open action and show an unknown title
until their header loads (older gateways retain their stored pin name); the footer
mounts at most sixteen unloaded pin controls per target and states any remaining
count. Recovery reads at most thirty-two protected addresses per pass. Failed
reads or admissions back off from thirty seconds to ten minutes, bounded to
1,024 entries; an explicit manual refresh clears the delay.
On the Mac, an occluded window's drawer counts as closed in its
`TargetPresentation`, so optional history refresh pauses and the window's
return restarts the refresh loop; sockets, activity and attention remain live.
Hidden drawers retain their last projection without observing live sidebar inputs.
History refreshes replace fetched headers even when the server corrects an
activity date backward. Local changes made during a refresh take precedence
over that in-flight response. Newly recorded local chats carry a persisted
pending-history marker. It protects them from missing history pages for five
minutes or until a page returns them; local retries renew that grace while
confirmed chats remain unmarked. Expired markers receive no extra protection,
and explicit removal, or Codex hiding the thread elsewhere (`thread/archived`),
removes the row.
A cached row absent from an authoritative recent page cannot retain a date that
would place it inside that page; older cached
pages and ties at that provider's page boundary survive that absence. An exhausted
provider can prune missing ordinary roots; child-only partial coverage cannot.
Pins, protected addresses and newer local mutations remain retained. Codex pages explicitly
sort by updated activity. The disk cache is versioned and rebuilt when its
projection semantics change; old file-based Claude dates cannot survive there.
An explicitly disabled Claude provider lists no sessions. A failed history
read remains an error, preserving the last snapshot without reporting a
successful refresh of an empty provider.

## Lifecycle and recovery

`GatewayClient` owns one generation-fenced WebSocket liveness loop. It probes
immediately after initialization and foreground activation. The timing owner
admits at most one pending probe and no more than one probe every two seconds.
Network-path updates request that same probe: pending or recent probes coalesce
without replacing their identity, dispatch time, deadline or RTT estimate.
Repeated active-scene callbacks are idempotent; backgrounding suspends probes.

A default-route update never closes a socket. `GatewayRoutes` uses available
Wi-Fi/Ethernet interfaces as hints for trying LAN candidates, independent of
which interface carries the default route. The same path identity preserves
verified LAN state and failure backoff. A new identity clears both so LAN can be
retried immediately; availability alone does not identify a path. Losing the
local-interface hint removes future LAN candidates, but the current
socket remains authoritative for its own liveness. A LAN subnet can stay usable
while the default Internet route switches to cellular. The WebSocket integration does not report
an interface-specific path, so receive/pong errors own immediate teardown for
both LAN and configured sockets; otherwise the bounded liveness
probe decides. The connection pump owns reconnect and replay.

The normal receive grace is `min(15 s, max(8 s, 4 × smoothed RTT))`, with the first
eligible successful pong seeding RTT and later samples contributing one eighth.
Grace starts at the later of ping dispatch and completed receive progress, and
an absolute deadline at the last receive plus seventeen seconds prevents
cadence rounding from extending the cap. The eight-second floor covers the
measured 256 KiB frame at 393,216 bit/s (5.46 s serialization) plus the tested
0.6–2.5 s cellular RTT range. The RTT multiplier tolerates bursts. The bound
assumes scheduler availability, including the one-second wake loop.

RTT uses the send-call timestamp and the pong timestamp captured in the socket
callback before its actor hop. The actor checks scheduling continuity before
accepting a sample, so both pong-before-wake and wake-before-pong orderings
exclude a suspended probe. A scheduling gap over three seconds grants fresh
normal receive grace without replacing a pending probe. Background/foreground
transitions fence old callbacks and start a fresh estimate. Path updates do not
reset the estimate or grant receive grace.

Before a text message above 16 KiB, the same ordered gateway writer sends
`connection/largeFrame {bytes}`. That announcement replaces the normal grace
with an absolute deadline of `bytes / 8,000 + 4` seconds. Only the next completed
application message clears it; pongs, path hints, foregrounding and delayed
scheduler wakes neither shorten nor extend it. Probes still coalesce and RTT
samples still exclude suspension. A stalled announced frame expires even when
pongs keep arriving. The seventeen-second silent-link bound applies outside
announced transfers; the existing 32 MiB message budget bounds announced grace
at 4,198.304 seconds. Gateway write and request budgets remain independent.
Older apps ignore this notification through `ServerNotification.unknown` and
`GatewayNotificationRouting`, including shipped tags 3.33.0 and 3.35.0.

Progress means a completed `URLSessionWebSocketTask.receive()` message or a
successful pong callback outside an announced transfer. Partial-frame bytes
are opaque: the measured `countOfBytesReceived` remained zero while bytes
flowed through a capped local proxy. An unannounced unfragmented message that
blocks both callbacks longer than the adaptive grace can still reconnect.
The announced-frame allowance assumes at least 8,000 payload bytes/s; it does
not promise uninterrupted arbitrary 32 MiB transfers or extend the gateway's
sixty-second write deadline. These policies never restart a gateway or agent.

Planned runtime or gateway replacement is one Rust-owned recovery transaction:

1. fence new ingress;
2. inventory and persist exact active root/child turns;
3. suspend leaves before parents;
4. stop the verified daemon owner;
5. start the matched replacement under a generation-bound grant;
6. recover the original thread and turn ids;
7. reopen ingress only after recovery and health gates pass.

The transaction persists queued steering and inter-agent mail, retains rollback
state until gateway and Desktop checks commit, and records terminal recovery
status in `~/.remote-coder/codex-restart-recovery.json`. Shell and launchd code
submit the transaction; they do not reconstruct thread state themselves.

A phone disconnect during a Codex turn hands completion to a temporary gateway
observer. It resumes the thread with `excludeTurns` and a newest-first page of
turn metadata, so the wire stays bounded for any history size. It finishes
its turn only on positive evidence: the turn's terminal row, another running
turn or an inactive thread. A turn outside that page is read through bounded
exact-turn pages, and on an active thread a turn missing from the page stays
unresolved. Pending starts after a restart reconcile through control-connection
metadata reads without subscribing. Queue attribution and a recovered turn's
final message come only from the newest turn's summary, read over a one-shot
connection because a user message may carry inline images. Threads in legacy
history mode still rebuild their turn list from the rollout inside the
app-server, so their resume and summary cost still grows with history; only
the wire is bounded.

Retiring legacy Codex profiles uses this same transaction to capture each exact
active task tree, suspend leaves before parents and stop the verified source
daemon through official commands. Adoption transfers captured work into the
durable default recovery journal before registry removal commits. A tracked
default restart provides the generation-bound startup grant when transferred
work needs one; adoption never independently restarts the default runtime.
Installer snapshots protect destinations until that commit. Once committed,
adoption is forward-only: rollback restores the previous binary while keeping
adopted native and gateway state and the default recovery journal. Old app
windows addressed to an enrollment may fail against the previous binary.

Every gateway SIGTERM interrupts instead of draining. When no prepared handoff
exists and Codex work may be active, the gateway runs the same stopped
transaction in-process. The host gateway persists its active Claude runtimes
before terminating their process groups without a CLI interrupt, so background agents stay resumable. The replacement
resumes each one with `--resume` in the host-default Claude profile with its
recorded cwd, model and effort, using an idempotent plain-text notice.
`host-daemon-rs/AGENTS.md`, *Install, restart and recovery*, owns the details.

## Voice paths

Browser dictation captures and saves audio locally, then hands a completed WAV
through the selected gateway to an opted-in Mac app. The Mac runs the native
batch pipeline and shared library; browser relay remains the fallback. The
gateway owns bounded operations, not audio or settings. The role keeps its
socket alive and reconnecting in the background. See
[Browser dictation](browser-dictation.md) for the wire contract and lifecycle.

The iOS and web voice pickers read the same ordered IDs from `voice/listVoices`.
The gateway fetches `GET /v1/live/voices` from its inference router at startup
and every five minutes. It retains its last valid list on failure and retries
once after 30 seconds before returning to that interval. Until the first refresh the list contains only Arbor. The router
validates each call against its current catalog. A removed voice can therefore
be rejected until the gateway catches up. No catalog fetch delays call startup.

RemoteCoder Voice Mode sends authenticated signaling/control metadata through
the gateway while WebRTC audio flows directly between the phone and OpenAI's
Live service. The gateway creates `gpt-live-1.1` on the configured inference
router with the selected voice, instructions and newest bounded history.
The returned Live session id is the phone's realtime thread id. It is separate
from the executor conversation. After media connects, one gateway task attaches
with the same key and the turns header. It requires the echoed header and
matching session snapshot before writing. Installed phones report connection
once per call, so automatic media recovery initiates bounded attachment without
a second greeting. The carrier waits for attachment before dialing.

The gateway translates one transcript delta stream per speaker and uses final
turns for history. It deduplicates replayed events and delegation IDs for the
life of the transport. A bounded worker submits spoken requests to the original
Codex, Claude or Gemini conversation. Codex uses the normal tracked turn start
or an exact turn steer, retaining conversation permissions. Live thinking carries
progress, commentary carries results and unscoped instructions carry steering.
One outstanding append at a time is matched by client event ID. A lost receipt
never authorizes replay. Closure drains the transcript tail.

The stable voice-session id identifies the logical call across media reconnects.
A legacy transport-loss notification can reconstruct bounded context on a new
media transport without creating another agent conversation. An explicit provider
closure is terminal: its reason is preserved, and the gateway fences automatic
reclaim even for older clients. A new explicit user start remains distinct.
Provider errors marked nonterminal remain diagnostic and do not retry speech.
Replacement waits for the predecessor to close before installing new media.

The iOS call lifecycle has explicit call and connection identities. Hang-up
enters `stopping` until cleanup completes; transcript tails remain recordable
but cannot reactivate the call. Replacement calls wait for that cleanup, and
callbacks from replaced connections are ignored. Startup belongs to the call
rather than the voice screen's SwiftUI task.

Each call owns its agent thread and working directory. Reconnect resumes that
thread without overriding execution settings and rebuilds bounded history
without reading the selected chat's identity. Composer and voice-header pickers
share one serialized conversation-settings path; acknowledged changes are merged
after asynchronous call preparation so a reconnect cannot restore stale values.
The voice-start response supplies the gateway's current model and effort.
The composer and voice header use `ConversationSettingsControls`: a native
Model menu, a Reasoning gauge button, and an icon-only Fast toggle. One solid
bolt is muted when off and uses the theme accent when on, sized alongside
the gauge in matching touch targets. Its on/off haptics use the shared rigid/soft
recipes and the native press treatment; state changes never swap or bounce the
glyph. Settings synchronize silently in the background, so ordinary updates
do not insert an indicator or change the composer height. The
gauge's needle and arc show the selected effort within that model's supported
range; Automatic shows A. After a user commits, the picker collapses before the
gauge sweeps to the new value with three light selection ticks. One view-owned
task cancels the delayed feedback on another interaction, model/selection
replacement, backgrounding or disappearance; restored settings do not tick.
Reduced motion applies the new value directly with one confirmation tick.
Its accessibility value retains the effort name. Unsupported
models disable the bolt and expose “Fast unavailable” to accessibility. The settings stay visible and reflow at narrow
widths and accessibility text sizes; Voice Mode stays bound to its call's thread
and provider, not the currently selected chat.

Settings → Models in Pickers → Codex and Claude Code store model visibility
separately for each provider through `ModelPickerPreferences` and `ModelVisibility`.
Existing Codex overrides keep their storage key and format. Claude families are
reported by the host in `model/list` when it has a router, with one row per active family. Visibility is saved by the bare family alias and families are shown by default. Older gateways and hosts without a router use the built-in family fallback. External Claude-harness rows retain Codex catalog visibility. While a specific Claude account is selected, the pickers further drop native families that account does not list, keeping the current selection.
The composer, voice picker, new-chat defaults and suggested shortcut models all
use the visible subset. Existing conversations and explicitly configured shortcuts
still resolve hidden models. New Claude chats use their preferred visible family,
then the first visible family; hiding all families leaves no default model.

Each provider's page there also stores its visible reasoning levels, separately
for Codex and Claude Code. `ModelPickerPreferences` owns it and `ReasoningEffortVisibility` intersects that preference with
the model's capabilities; Max and Ultra are hidden by default. The slider stops,
gauge range, new-chat default picker and Voice Mode shortcut options all use
that same intersection. A hidden selection moves to the nearest visible level
(lower on a tie), clamping both ends. Automatic stays available, and is the
only choice when every explicit level is hidden. Visibility changes update
loaded conversations through the existing settings queue; reopened conversations
are reconciled after their current settings read. This changes subsequent
settings/turns, without interrupting an already-running turn.

Reasoning opens one screen-level floating picker, never a native reasoning menu
or a slider inside the composer. `reasoningPickerOverlay()` belongs to the chat
and voice screen roots, above their safe-area insets. The neutral material track
expands and fades from the held touch position (the control center for a tap),
with a broad feathered backdrop fading independently. The transition applies
before screen positioning so its anchor belongs to the track's local bounds.
The backdrop extends beyond the composer without changing layout or keyboard
focus. Reduced motion uses opacity only; reduced transparency uses an opaque
backing. The model name and larger effort label remain above the track.

A tap leaves the picker open for a second-touch adjustment; holding permits
press-slide-release in one touch. Both paths preview Automatic plus the model's
supported efforts and commit once on release. A hold without movement leaves
the setting unchanged. Dragging vertically away cancels; a tap outside, Close,
or accessibility Escape dismisses a tap-opened picker. While held, the overlay
never takes the originating touch. A UIKit button owns primary activation and
one `UILongPressGestureRecognizer` owns the continuous hold. Its normal
`cancelsTouchesInView` behavior cancels button tracking only after recognition;
a short touch remains a button action. Do not attach a high-priority SwiftUI
hold sequence to the trigger: the physical-tap regression reproduced lost
button actions on iOS 27. UIKit forwards move/end/cancel directly, without a
second drag recognizer or a GestureState-reset race. Composer
focus taps use a transparent overlay above the glass with the current bounds of
buttons and the text field subtracted from its hit-testing shape. Layout anchors
keep those exclusions aligned through keyboard, attachment, and text-size changes.
Empty padding and gaps focus the input; control touches never enter that gesture
or summon the keyboard underneath a newly opened picker. The opened
picker uses a native Slider accessibility representation.
Conversation/model/remote-setting changes, viewport changes,
and leaving the foreground discard the transient session. No intermediate
preview reaches the settings binding or the gateway.
Applying and failed settings are scoped to the conversation they
belong to, including when another chat or voice call is visible. Both pickers
restore the same remembered reasoning choice when changing models. Opening a
conversation shows the settings its switch header or saved header names at once,
as `confirming`. The picker, queue and submission wait until the host confirms
them, so a saved choice never overwrites a newer one. A loading
line, here or in place of the workspace, transcript or history list, goes through
`LateContent`, which stays empty for the first half second.

Manual picker operations are the only writers of new-chat preferences, shared
by Codex and Claude and by the composer and voice header. Settings offers
independent model and reasoning policies: last manually selected (the default)
or a fixed choice. Fixed policies retain later manual choices for switching back
to last-selected mode. New chats and App Default shortcuts resolve these same
policies; a hidden or unsupported default effort clamps to the visible range
without overwriting the preference. Likewise, a preferred Codex model that is
hidden in Settings or absent from the host's `model/list` resolves to the app's
initial model (`NewChatDefaults.initialCodexModelID`) when visible, then the
host's `isDefault` model, then the first visible one. Applying that resolved
default does not record it, so the stored preference stays unchanged. Speed retains the last manual Standard, Fast, or Ultrafast choice independently of
model support. An unsupported preference resolves to Standard for the current
model and is retained when switching back. Ultrafast is offered only for Codex
models that advertise the tier. A short tap selects ordinary Fast from Standard
or Ultrafast, and selects Standard from Fast. Holding the control switches
between Ultrafast and Fast on models with both tiers. New-chat speed uses one
synced value at `codex.fastModeEnabled`. Existing Boolean values mean Standard
and Fast, and the string `"ultrafast"` selects Ultrafast. An older client's next
Boolean write replaces that choice in the same preference. Opening a conversation or applying a shortcut's explicit configuration
never changes these preferences.

New Chat actions use the configured provider on the physical host default,
including after viewing a conversation from the other provider. They keep the
current folder when the destination is on the same host. Changing folders in
the workspace also starts a chat using that default; it never substitutes the
previous conversation's provider default.

The Codex catalog starts unknown while its cache is unread. The target owns
asynchronous restoration; a storage actor loads, decodes, prepares and persists
the list, and the main actor applies the result. An explicit provider choice
survives that wait. Cold Voice Mode preparation awaits the cache before model
validation, and retirement cancels and joins cache and refresh tasks.

Moving a new draft transfers its model identity and user choices. The destination
resolves that identity through its own host catalog; an unread list or
unoffered model clears the selection and blocks sending. The screen retains the
requested identity and lookup failure, explains discovery and unoffered-model
failures separately, and retries that model when discovery refreshes. Discovery capabilities,
including automatic Daybreak Blue, always come from that destination. A successful
refresh that removes an active conversation's model keeps its identity and current
reasoning choice through the unlisted representation, dropping advertised Blue.
Later discovery restores the listed capabilities.

Conversation restoration does not invoke picker actions or write temporary
provider defaults. It reads cached settings and metadata-only `thread/read`,
preferring the server's configured model and effort. Missing effort readback
retains a known saved or observed choice for the same model. The selection revision
and conversation load identity prevent a late read from replacing a newer edit.
Settings unavailable from both sources block dispatch with a retry action.
Live `thread/settings/updated` events update only their owning conversation;
their payload supplies model, effort and tier without rereading the metadata
document. Runtime settings are persisted as observed values separately from
acknowledged versioned metadata. Restoration uses those values without a remote
read; absent tier readback stays unknown. Reads started before an observation
cannot clear it. A later read reconciles it when the settings agree or its
acknowledged revision proves a newer preference than the observation's captured
baseline. Runtime tier readback never replaces the acknowledged speed preference.
Observations carry local receipt time and no invented runtime server revision,
mutation identity or selection source. Historical replay never reinstates old settings. A pending explicit edit wins
over notifications until its latest response arrives. Per-session metadata
stores the requested speed preference and whether it records an explicit selection
or an observed runtime setting. Loaded Codex thread reads expose the current tier
in `thread.extra.serviceTier`; this live snapshot takes precedence over metadata.
Both `fast` and `priority` mean Fast. `ultrafast` is a separate tier. Cached and unloaded threads have unknown
readback, shown by a question mark on the Fast control, and preserve the remote tier
on sends, reasoning changes and forks. Native cold resume restores the latest
thread-owned settings snapshot; native forks inherit the source's live or persisted
tier. An owned snapshot with no tier means standard routing, while a history with
no owned snapshot retains configured behavior. A drawer fork never borrows the
visible conversation's tier. A Claude fork's selection is the source's session
metadata, which the gateway copies to the fork and the app syncs before opening
it. A normal resume supplies live readback without making history browsing
resume a thread. Dispatch captures the selection revision
with its settings before suspension; readback cannot replace a newer or pending edit.
Voice startup, refresh and incoming calls apply readback under their conversation,
host and call ownership checks. Unrepresentable tiers such as `flex` remain
unknown to the Fast control and are omitted on unrelated edits; observed state
does not overwrite the remembered user preference. `conversation/settings/update` omits an
unknown tier, sends `fast` or `ultrafast` for an accelerated tier, and sends
explicit null for Standard. Conversation metadata keeps the
legacy `fastModeEnabled` encoding for Standard and Fast. Ultrafast adds
`speed: "ultrafast"` alongside the Boolean projection. The gateway
preserves that omission/null distinction for both future and active settings. A newer explicit selection for an unloaded Claude thread
survives until its next turn, while legacy metadata cannot override a known
server model. Metadata synchronization merges against the current local state
after remote reads, and malformed remote data remains an error.

Claude `thread/read` and `thread/resume` expose that conversation's warm-runtime
settings when present. Otherwise they report the latest real assistant record's
model and effort, excluding sidechains and synthetic model records; unavailable
values remain null. The host's default model is only a new-thread fallback.
Reads use the latest settings snapshot without waiting for lifecycle exchanges.
Resume is a command: when a failed settings apply left readback unknown, it
recovers settings through the runtime's serialized `get_settings` before replying.

The voice screen separates the ongoing call from its transcript. Chat minimizes
the screen while the call continues; Transcript opens a sheet with the call's
available transcript and live speech. A compact status replaces the decorative
orb and reports microphone mute explicitly. Mute and End call continue through
LiveCommunicationKit actions; Speaker is a speakerphone toggle whose selected
state follows the actual audio route. Audio controls enable once connected, while
End call remains available during connection and reconnection. Failures expose
Try Again and speaker-route failures are shown in an alert.

`conversation/settings/update` changes execution settings independently of
media. Codex applies active settings through exact `turn/settings/update` and
future defaults through `thread/settings/update`; this requires the shared
`features.step_model_switching` setting. Claude updates its existing process
through runtime controls, checks readback, and reports `nextTurn` while a CLI
query still owns the old selection. The UI displays that pending boundary.
Neither provider can change a request that has already been sent to its model.
Fresh Codex threads already exist in memory before their first user message
materializes a rollout. Settings changes read live thread metadata, resume only
unloaded threads, and request turn history only for active threads.
An observed active-turn identity avoids history even before its first message
is persisted. If a hot update fails after future defaults were accepted, the
RPC acknowledges `nextTurn` with a warning so the app retains the new settings.

A Voice Mode call the user starts greets them once. When its first WebRTC
connection and the system audio session are both up, the app plays a short cue
on the call route and sends `voice/session/connected`. The gateway asks GPT Live
for a short greeting through Live commentary. A connected call plays the matching
end cue before releasing the route. Both cues are optional and the end cue can
hold system audio only for its own length.
`VoiceSession` records the greeting, so a repeated report or a media reconnect within
the call never greets again. Agent calls greet through `calls/connected`
instead. A failed greeting request is logged and never fails the call.

In-app calls share `host-daemon-rs/prompts/voice-mode.md` for conversation,
interruption, delegation and goodbyes. Incoming calls add the opening brief.
The same conversation receives follow-ups. A handoff carries the exact incoming
call ID for `end_call`. User-started calls use `end_voice_call`. Ending the
connection leaves accepted work running. Telephone calls keep a separate
scoped prompt and carrier lifecycle.

The gateway can end a call even when GPT Live handles a goodbye locally.
Each finished in-app user line goes alone to Jev through the configured
router's OpenRouter Decisions endpoint. A score of at least 0.90 arms a close
independent of the wording of the voice reply. Below 0.50 it vetoes a
streamed sign-off. Otherwise, including service failure, the local reply
check still works. The call log records the score or failure and latency.
New user speech cancels the previous check and any automatic close.
The gateway allows 1.5 s of quiet after the reply, with a 10 s cap from
arming. Transcript timing approximates playback. The client treats a terminal
state as immediate, so publish it only once the wait has finished.
A turn completing in the live call's conversation skips its user alert, even
if the call ends by the time that alert reaches the delivery queue.

Joining Claude voice observes existing work through Live commentary; only spoken
requests create handoffs. Handoffs bind to the provider's echo of the exact input
UUID, even if a previous turn finishes before that input is consumed. Synthetic
runtime context and CLI model-change echoes never become visible user input or
phantom active turns. Typed and spoken work share an agent process. Leaving
voice stops the output route without interrupting work.
The shared conversation projection displays a native voice delegation's input
with its spoken excerpt in an expandable row. A transcript-tail flush becomes an
expandable “Voice conversation ended” row. Assembly orders hang-ups across turn
boundaries using their recorded Codex item positions. Without positions, it
keeps the turn order. The original provider item remains in the canonical
checkpoint. Malformed envelopes and local authored text stay intact.
Claude handoffs use escaped fields and pass native tail flushes through once
as querying synthetic CLI context. Live and replay omit that internal user
record, while the provider file and voice history retain the transcript.
Authored or ambiguous nested XML keeps its original text and client identity.

The Voice Mode shortcut configures the agent model, reasoning effort, and fast
mode using the app's model catalog and capabilities. Unconfigured values use
new-chat defaults; shortcut overrides never rewrite those defaults. Both active
launcher intents run in the main app with iOS 27 execution-target declarations.
Their request and configuration are stored together in one expiring record;
an enqueue notification delivers requests immediately when the app is active.

## Speech relay

Composer Only Mine uses SpeechKit's optional `SpeakerRecognition` product.
The workspace owns one `DictationVoiceProfiles` store in the device's app
container, shared by per-host controllers and independent of the optional
dictation library. The explicit Voices choice and forget timestamp use existing
preference sync; biometric templates never sync or enter backups. Without an
explicit choice, Azure MAI-Transcribe-2.5 defaults to Only Mine and other models to
Everyone. The effective capture model resolves this default once at capture.

The existing capture sink supplies a separate 16 kHz mono PCM16 feed when the
provider uses another rate. The same recognition chunks reach the shared check
and the check, which hands its admitted audio to the label request. At stop the check may request Azure
speaker phrases through the existing relay, overlapping ordinary transcription.
When the watcher heard nothing, a line break in an Azure MAI-Transcribe-2.5
transcript, which marks another speaker, requests them once that transcript
arrives; `DictationVoicePolicy` states this for that model only, because other
models break lines at paragraphs.
That request starts after the transcript, so its whole upload counts against
the delivery budget; the budget was calibrated on requests that overlap
transcription, and this case is unmeasured. The outcome log's `labels_trigger`
(`watcher`, `transcript` or `none`), `upload_ms` and `labelled_reply_ms` are
there to measure it.
Untrusted profiles, Everyone and a negative watcher with no marked speaker preserve ordinary delivery.
A missed delivery budget records a failed outcome and preserves My Voice's
profile status. Saved recovery recordings skip Only Mine because they have no
live watcher evidence. Failure or a missed delivery budget keeps the selected provider's text. User cancellation cancels both requests.

`DictationTranscript` carries delivered and everyone's text, filter outcome and
actual model provenance. The library stores the original provider output and
any filtered Azure output as a child version using existing result kinds.
Historical cleanup versions remain readable. The local composer
persists everyone's text and tracked insertion ranges with its draft. Restore
Everyone replaces those dictation ranges without another transcription;
unrelated edits move ranges, replacing their text removes them, and sending
clears them. Live learning follows the shared check. With the library enabled,
its recent local originals can teach the profile once; replay downloads no audio,
verifies the library's account when a cold launch has not yet done so,
and validates the account lease before applying candidates.

Native composer dictation uses SpeechKit's provider protocols directly through
llm-router. `GatewaySpeechAccess` supplies `.router(LLMRouter(origin:key:))`
for Azure, ElevenLabs and AssemblyAI. `GatewayDictationCredentials` owns a
per-host device-only Keychain item, bound to the gateway connection. The initial
read and a router 401 fetch `{origin, key}` through authorized, uncached
`GET /dictation`; a saved upload retries once after refresh. Cached dictation
works while the gateway or Tailscale is unavailable. The delivered key has only
the router `dictation` operation, never inference, synthesis, Copilot or account
access. It is separate from the gateway's router key.

MAI-Transcribe-2.5 uploads FLAC at stop, including Only Mine's labelled request;
`DictationUploadAudio` owns the format choice and SpeechKit owns the lossless
encoder. ElevenLabs and AssemblyAI retain their realtime WebSockets. Dead
OpenAI/Gemini dictation models and Gemini cleanup have been removed. Historical
library results retain their provenance. Realtime Voice Mode remains separate.

The legacy gateway speech relay is retained for the web client and already
installed native builds. Its contracts below still apply to those callers.
The gateway handler (`host-daemon-rs/src/voice/speech/relay.rs`) admits a request in a
fixed order: bearer authentication, provider, installation policy, operation
allowlist, drain state, capacity, then the provider credential. Each step has one
typed rejection, and every rejection the relay generates carries a
provider-independent marker. An HTTP rejection has an
`X-Speech-Relay-Rejection: <kind>` header, plus a
`{"remoteCoderSpeechError":{"kind","message"}}` body for people reading it. A
WebSocket request is admitted and its upstream connected before the client
upgrade, so admission and connect failures are marked HTTP responses too; only
revocation, drain and upstream failure close an upgraded socket, with code
`4000 + status` and reason `speech-relay-rejection:<kind>`. Provider HTTP
responses, including provider errors, and provider close frames pass through
verbatim, so SpeechKit's existing provider error handling still applies. The
response-header allowlist never forwards a provider header named like the marker.
A stop after an HTTP response has started streaming (revocation or drain
mid-body) cannot add a header; the client sees a truncated body.

| Kind | Status | Close after upgrade |
|---|---|---|
| `unauthorized` | 401 | 4401 on revocation |
| `authenticationUnavailable` | 503 | 4503 when the lease recheck cannot read credentials |
| `notPermitted` | 403 | — |
| `operationNotAllowed` | 404 | — |
| `capacity` | 429 | — |
| `draining` | 503 | 4503 |
| `credentialsUnavailable` | 500 | — |
| `requestTooLarge` | 413, HTTP only | — |
| `upstreamUnreachable` | 502 | — |
| `upstreamRejected` | 502, WebSocket connect only | — |
| `upstreamFailed` | 502 | 4502 |

Forwarding is allowlisted in both directions: a fixed set of request and response
headers, no redirects, and the client's `Authorization` plus any `key` or
`access_token` query pair dropped before the host's llm-router key is injected as a
sensitive header. Paths are matched on raw segments, so encoded separators and
dot segments never reach a provider. Responses stream as they arrive. The web
client's Gemini spoken replies still target the removed Google vendor and have
no upstream; that web change is outside this native dictation migration. An installation grant is rechecked every five seconds
for the life of a relay; revocation closes it as `unauthorized`. Shutdown cancels
every relay as `draining` and waits at most three seconds, alongside the gateway
drain. Each relay writes one `speech` journal line (see
`docs/host-observability.md`).

Liveness bounds (pings, the body-idle timeout, limits) and the router vendor
mapping are in `host-daemon-rs/AGENTS.md`, *Speech relay*, and
`host-daemon-rs/README.md`, *Speech providers*.

SpeechKit maps the marker, in relay mode only and for every provider, to
`SpeechKitError.relayRejected(kind:)`. A realtime dictation reports it wrapped
in `RealtimeDictationError.connectionFailed` or `.streamFailed`.
Installed older clients may still report those relay rejections. A gateway
without the relay answers an unmarked 404. Current native dictation uses the
separate direct credential path above.

## Sources of truth

- [Glossary](glossary.md) — vocabulary, each term's owning type and contract doc.
- [`host-daemon-rs/AGENTS.md`](../host-daemon-rs/AGENTS.md) — gateway topology,
  runtime package, restart and recovery, Claude provider, agent tools and voice
  gateway contracts; [`host-daemon-rs/README.md`](../host-daemon-rs/README.md)
  covers configuration, installation and local operation.
- [`RemoteCoder/AGENTS.md`](../RemoteCoder/AGENTS.md) and
  [`Core/AGENTS.md`](../Core/AGENTS.md) — iOS app and Core package rules.
- [`dev-tools/AGENTS.md`](../dev-tools/AGENTS.md) — RPC/debug CLI and live probe
  contract.
- [host-observability.md](host-observability.md) — logs and retrospective
  incident workflow.
- [conversation-agents.md](conversation-agents.md),
  [automations.md](automations.md),
  [provider-accounts.md](provider-accounts.md),
  [owned-operations.md](owned-operations.md) and
  [repository-model.md](repository-model.md) — the focused contracts they name.
- Codex protocol drift — compare exact fork revisions with
  `git -C <codex-source-checkout> diff <old> <new> -- codex-rs/app-server-protocol/`;
  generate a candidate schema with `CODEX_BIN=<candidate>/bin/codex just codex-schema`
  into ignored `build/codex-schema/<version>/`.
- [codex/compatibility.json](codex/compatibility.json) — exact approved release
  source/version/hash identity; private acceptance receipts remain outside Git.
- [private upgrade operations](https://github.com/emileberhard/RemoteCoder-deploy/blob/main/AGENTS.md)
  — executable matched-build and two-host deployment workflow.
- Dated plans, performance passes and validation records are history under
  the private operator archive; current code and these contracts win.

### Observing conversations opened in another client

Each target model owns a `ConversationObservationCoordinator` for its selected,
foreground Codex conversation. It subscribes to an already loaded runtime through
`thread/subscribe`; an unloaded conversation stays a stored-history view until a
runtime-start notification permits retry. Selection, backgrounding, disconnect,
and retirement cancel the capture and release its connection-scoped handle.
Execution subscriptions remain independent, and browsing never resumes a thread.

The gateway's real connection carries an ordered receipt identity and sequence.
The session buffers notifications while obtaining the acknowledgement and bounded
checkpoint pages, merges canonical item IDs, then replays only notifications newer
than that acknowledgement on the same connection. Persisted completed versions
win over partial text prefixes. Publication also checks the selected session and
viewport revision, so a slow capture cannot replace a newer selection or page.
Late successful subscribe responses retain owned cleanup with bounded retries.

The checkpoint's `liveItems` includes available ephemeral items and unfinished
text and establishes append authority for those exact items. Incomplete persisted
history rows preserve an already owned live prefix but do not establish one.
Where no live prefix is owned, an incomplete row replaces the shown text only
when it extends it. A running Claude or Antigravity chat therefore opens with its
saved partial text, a lagging row never shortens text streamed before a gap, and
that item's later deltas wait for its completion.
`historyUnavailable` exposes bounded ephemeral eviction through the existing
limited-history presentation. Legacy rollouts project incrementally without
rewriting their source or loading the entire transcript. Passive observation never
acquires approval or dynamic-tool request ownership.

## Ownership and persistence contracts

The current host lifecycle, draft admission, metadata transaction, request task ownership, per-conversation Claude coordination, credential migration and build/deployment contracts are maintained in [Operation ownership](owned-operations.md). The owning implementation and regression tests accompany that document.

`UndecodableStoreRecovery` owns set-aside for marks and realtime voice history.
It preserves the original bytes in numbered sibling files, retains the three
newest copies per store, and logs each oldest-copy eviction. Existing
`*.undecodable.json` copies count as the oldest. Preservation and retention
failures propagate to the store and are logged; they never report successful
recovery. Unexpected directories or symbolic links at archive paths are left
untouched.
Eviction starts only after the current source has been preserved, including
when a previous cleanup failure left more than three copies.

### Automatic conversation titles and done suggestions

The gateway owns one turn-review runtime in `gateway/conversation_review.rs`:
trigger, host slot, dialogue snapshot, Jev client and trace.
Plain title and done consumers select their questions independently. A completed
user turn with a readable goal may need a title; any completed turn, including
an agent-initiated turn, may be probably done. Purposes and delegated agents are
excluded from both; user-chosen names are excluded from automatic titles, and
pins from done suggestions. Threads must be idle and non-ephemeral. No
applicable question means no request.

The chronological dialogue reduces tools to short labels, preserves its bookends
and marks omitted middle context. One Jev request carries whichever questions
apply and retains the context-limit retry. Codex titles use `thread/sample` with the expected turn ID. Codex inherits
the conversation's model and effort baseline, captures one reply privately
and discards the sample. The gateway owns validation and the rename. Native snapshot
checks of that thread discard stale title results; activity elsewhere on the
account does not. Done verdicts do not reread
history or acquire conversation admission; newer activity makes the stored
suggestion expire. Each consumer handles malformed answers and apply failures
independently, with separate outcomes in the trace.

At done probability >= 0.90, the gateway writes `doneThrough` before title
writing; otherwise it clears it. Writes happen only on change and publish the
ordinary marks delta. Codex uses native turn `completedAt`; Claude uses the
transcript header's `lastTurnCompletedAt`, fenced to the judged turn. These are
the drawer's completion sources. Explicit Unsettle clears the suggestion and a
transaction rejects a positive verdict when `active(through)` covers the judged
completion. Read marks and unrelated account activity do not discard it. Jev never
settles, reads or pins a conversation. The README owns model policy; the
calibration records stay in the private operator archive.

The same runtime gives a new conversation an early title. Fifteen seconds after
its first `turn/started`, `conversation_review/early_title.rs` asks the writer
for a title mid-turn without a judge; a Claude side question answers while the
turn runs. The drawer row's context menu offers Regenerate Name, which calls
`conversation/title/regenerate`. Manual Rename protects the chosen name from
automatic titles until Regenerate Name clears that protection. Pinning does not
change a name. All three paths commit through `Gateway::commit_title` and the
per-thread rename owner, so a manual rename wins and every write is traced.

### Conversation drawer order

The drawer has two views, chosen in its View Options popover and kept in
`ConversationDrawerPreferences` with the Unread Only filter and the folded
sections:

- **Priority** (the default): pinned rows under a Pinned header, by conversation title,
  then, under a Chats header, every other unsettled row ranked by
  `ConversationDrawerRank`, then the Settled shelf.
  The Chats header appears only below pinned or automation rows. Its tiers are, in
  order: needs you (an unseen question or a waiting turn), running, unread, then
  recent. Within a tier the newest activity comes first. Badges explain a
  row's position, so there are no further headers.
- **Projects**: pinned rows as above, then one section per project holding its
  unsettled rows, ordered by its newest row, each row ranked as in Priority,
  then the Settled shelf. A project with no unsettled rows has no section. A
  project is resolved on its
  host by `conversation/projects/resolve`: the normalized Git remote when the
  working directory has one, so the same repository on two Macs is one section
  labelled with each row's host; otherwise the repository root; otherwise the
  directory itself, which only matches on its own host. Sections fold, and a
  folded section shows whether it has unread rows and its most urgent activity
  (needs input, then working, then checking status), plus its row count on
  iOS. On iOS an unfolded
  section shows five rows and a "Show N more" item that lasts until the drawer
  closes; the Mac shows every row.

The Pinned section folds in both views, like a project section, and pinning a
chat unfolds it.

Activity is `latestActivityAt`: the later of the provider's `recencyAt` (the
creation time when absent) and the last finished turn. Tool calls, streamed
text, settings and renames do not change it. Interrupted and failed terminal
turns count as finished turns.

A done suggestion holds only while `latestActivityAt <= doneThrough`, with no
purpose or pin. New activity invalidates it without a marks write. Current
non-live Chats rows show a green outline settle checkmark labelled "Probably
done"; live rows and Settled-shelf rows do not. The suggestion is only that
badge: it never changes a row's rank, because a wrong suggestion that moved a
row down lost it among the others. The badge updates immediately.

On iOS, ranks are captured when the drawer comes to rest open and held until the next
opening, so a completing turn or a changing badge never moves a row under the
finger. While the drawer slides open it shows the rows it prepared when it last
came to rest closed, ranked as of then; a rank change since then reorders once
it settles open. A
settlement mark change from any device or agent re-ranks its row at once. Pins
change order through snapshot assignment. New rows keep their first admitted
rank. Order
changes wait until scrolling and swipe actions are idle; content changes apply
immediately. The iOS drawer uses opaque content surfaces, with rising rows above
their neighbours during a smooth reorder. Reduce Motion disables that motion.
The Mac source list recomputes rank on each observed change while visible.
During scrolling, menu tracking or a navigation burst it keeps row content
current and holds one latest order until idle. Explicit pin and settlement
edits apply immediately. On macOS 27, removing a
row while its project section moves offscreen can leave an orphaned native table
row over the section that replaces it. The list clears the inherited animation
transaction; its bottom status bar keeps its own animation.
Date labels are projected once per snapshot using a day-keyed cache bounded to
2,048 entries.
Unread Only keeps rows unread at opening or since, plus the selected row.
On Mac, membership starts when the filter is enabled and resets on window
activation, reopening, filter removal or Mark All as Read. Ranks stay live.
An explicit settlement change invalidates that row’s prior membership.
On iOS a row captured as settled that turns unread shows in Chats at its
captured rank. Other settled rows stay hidden.

Rows whose purpose is `probe` are hidden unless live or selected. Unpinned
`automation` rows appear in their own collapsible Automations section after
Pinned and before Chats/projects, with an automation symbol that remains when
pinned. Pinned membership takes precedence and each row appears once.
Automation membership takes precedence over settlement; the stored settlement
and its actions remain intact.
The Automations fold is a device preference and starts expanded; expanded, it
shows its first five rows plus the selected row until "Show N more" reveals the
rest for that drawer opening. Collapse and
Expand All include every collapsible section. Any purpose (`probe` or
`automation`) means a finished turn never counts as unread; within its section,
a row rises through the needs-you and running tiers, or when marked unread.
Purpose belongs to the marks document: service-created threads are marked,
while an exact existing target retains its purpose unless deliberately adopted
as a dedicated automation conversation.

Settling means "done for now". A settled row leaves Chats or its project for the
**Settled** shelf at the bottom of both views. It stays readable, searchable and
resumable. `ConversationMarks.isSettled` derives it with `now` = the layout's
capture time. A row is settled when it is not live (it needs you or runs a
turn), not pinned, not unread, and its settlement says so:

- `settled(through)`: settled while the row has a purpose or
  `latestActivityAt <= through`.
- `active(through)`: not settled while `latestActivityAt <= through`.
- Otherwise, and without a settlement: settled once `latestActivityAt` is at
  least three days (`ConversationSettlement.automaticAfter`) before `now`.

A new prompt or a finished turn from any origin moves `latestActivityAt` past
`through` and makes the row unread, so it un-settles a manual or automatic
settle without a write. A Claude wake's synthetic input is not a prompt: until
its turn finishes, only its request time can make the row need you.
Purpose rows keep a manual settle across their runs and rise only while live.

A row needs you while it has an unseen question or a waiting turn that no
settlement covers (`ConversationMarks.coversRequest`). A request's time is the
newest unseen question's ask time or, for a waiting external session, the
gateway's `waitingSince`, whichever is later. Settlement covers a request made
at or before `settled(through)`, or at least three days before `now` unless an
`active(through)` still holds the row. A covered request leaves the row to
ordinary settlement, so a parked Claude Code background job that `claude agents`
still lists as blocked months later moves to the shelf instead of staying on
top, while a question asked today in an old conversation still needs you. A
request without a time (a waiting session without `waitingSince`) needs you
until a manual `settled(through)` covers it while `latestActivityAt <= through`.
The needs-you tier, section and Quick Entry
markers, the Mac menu bar item and the Dock badge all follow this rule through
`ConversationDrawerRank`; the row itself still shows its question badge and
activity symbol. The Mac's `AttentionCenter` rechecks when the earliest
uncovered request becomes three days old and when the system clock changes.
Pins are the durable way to keep a quiet conversation in front. Nothing is
settled, and Settle is not offered, for a target whose acknowledged marks
document has `schemaVersion` below 2 or is unknown: an older gateway rejects a
batch with an unknown op, which would block every later mark change.

The shelf is folded by default; its fold is kept in
`ConversationDrawerPreferences` like the Pinned fold. Rows are ordered newest
first. Unfolded, it shows 10 rows and "Show N more", which reveals 25 more per
tap until the drawer closes (`ChatWindowModel.settledRowLimit`). The selected
row stays visible while the shelf is folded or beyond the limit. Search covers
settled rows and ignores the fold and the limit.

Settlement is captured with each rank, so activity-driven changes and the
three-day automatic settle wait for the next capture. Each rank also records
the row's settlement mark (`ConversationDrawerRank.SettlementMark`: unavailable,
automatic or the explicit `settled(through)`/`active(through)`) and this app's
`ConversationList.settlementEdits` count for the row. When either changes, the
projection replaces the row's captured rank and the row moves as soon as the
change arrives, once scrolling and swipes are idle, through snapshot assignment,
like a pin. On an explicitly settled row the mark also notes whether a pin
overrides it, so a settle anywhere that only clears the pin still moves the
row. Read state is not part of the mark: reading a row or marking it unread
keeps its captured rank, so a settle elsewhere that only clears a manual Mark as
Unread waits for the next capture. The mark changes with a
`conversation/marks/changed` delta from another device or agent and with the
marks read after reconnecting; a settle, unsettle or undo here also bumps the
count, which re-ranks the row even when the mark keeps its value. A drawer captured before its
gateway's marks were known re-ranks every row of that gateway once they
arrive.

Settle is unavailable for running rows. A waiting row or one with an unseen
question can be settled. Settling records `through` as the later of
`latestActivityAt` and the row's newest request time and marks the row read, so
the requests it showed stop needing you and a newer one needs you again
(`docs/async-questions.md`, *Attention*). The row menu offers Settle, or Unsettle on
a settled row. On iOS the trailing swipe settles or unsettles, and the
selection bar offers Settle N, or Unsettle N when every selected row is
settled. On the Mac, ⌫ does the same for the selection, the batch menu has
Settle N Chats and Unsettle N Chats, and a checkmark on a hovered row settles
it. Settle Conversation (⇧⌘S in the Mac's Conversation menu, and in the ⌘K
palette on both platforms) settles or unsettles the open conversation and
keeps it on screen. It uses the captured settlement only while the drawer or
sidebar is visible and live settlement otherwise, and it never settles a
delegated agent conversation. Settling records
`settle(through: latestActivityAt)`, which also marks the row read and unpins
it. A settle from the drawer or sidebar then shows a 5 s notice with Undo, which
records `unsettle(through)` and restores the prior pin and unread state
(`ConversationMarks.settling`). Settle Conversation offers no Undo: running it
again unsettles.

The app has no Archive. Codex's native `thread/archived` notification means
Codex hid the thread elsewhere, so the app drops its header like a deletion;
`thread/unarchived` refreshes the list.

A turn is unread when it finished after the conversation's last seen completion
and after the host's read baseline. A conversation's finished turn is seen when
the presented transcript itself carries that completion while it is on screen:
its host is visible, the app is active and the history panel does not cover the
transcript. The iPhone's overlay drawer must be closed; the Mac's sidebar can
stay open beside the transcript. The mark is the
transcript's own completion timestamp, never the drawer row's, so a stale or
not-yet-loaded transcript cannot mark a newer turn seen. Transcripts take it
from live `turn/completed`; Codex transcripts also from the native turns they
read, since `thread/read` and subscription headers carry no completion time, and
Claude transcripts from their headers. Claude's live value is the gateway's
receipt time, taken after the transcript's terminal record, so it can mark that
turn seen but, for the reason below, never becomes the row's timestamp. The
transcript checkpoint persists this value, so an offline reopen can still mark
the turn seen. Rows also offer Mark as Read and Mark as Unread, a selection mode
marks or settles many at once, and Mark All as Read moves the read baseline
to the time it was chosen, even when the change reaches the gateway later.

Pins, read state, purposes, settlement, done suggestions and mutes are conversation marks, owned by
each gateway in `conversation-marks.v6.json` beside its turn state and shared by
every device. `conversation/marks/read` returns the whole document;
`conversation/marks/update` applies up to 500 changes and returns a revisioned
delta, which the gateway also broadcasts as `conversation/marks/changed`. Both
carry `schemaVersion`; a missing value means 1. The
document's read baseline is set when it is first created, so existing history
starts read. Schema 6 adds `muted` and imports v5, v4, v3 or v2 on first load, or v1 through the
settlement conversion, leaving every older file untouched for rollback. Rows
offer Mute and Unmute from schema 6, and a muted row shows a bell with a slash;
pending mute changes are dropped when a gateway reports an older schema. A
muted conversation gets no turn-completion alerts, while Codex questions,
`notify_user` and failure alerts still arrive (`host-daemon-rs/AGENTS.md`, *Push notifications*). A legacy
pin name becomes a pin and a pending rename; the control-owned drain skips a
name equal to the thread's current name, or for an untitled thread a name found
in its raw preview or existing prompt summary after trimming whitespace and a trailing ellipsis. It retains
other failures for retry. Manual rename,
regeneration and forgetting a thread cancel its pending carry-over. A schema 5
pin is a flag; the provider thread's name, then preview, supplies its title.
Clients retain the old named-pin behavior against gateways below schema 5.
`doneThrough` is gateway-written and is not an update operation.
Each host's `ConversationList` keeps a
`ConversationMarksReplica` in `conversation-marks.v2.json` in its storage
directory: the last acknowledged document plus unsent changes (at most 2,000),
applied optimistically and sent in order once the host is reachable. Each
connection reads the whole document and sends pending changes. While a read
failed or changes stay unsent, the marks worker retries on its own (2 s
doubling to 30 s, at most eight attempts until the next connection's sync).
`quiesce()` cancels a scheduled retry. `suspendMarksSync()`, called when the
scene disconnects for the background, also stops the worker before its next
RPC, so no marks request reopens a socket the lifecycle closed; changes made
meanwhile stay pending until the next connection's sync resumes the worker. Until the
first successful read the read state is unknown and no row is unread. A file
that cannot be read leaves the replica unloaded until the next launch; one that
reads but does not decode is kept beside it through `UndecodableStoreRecovery`.
Without the versioned marks file, the first load
imports the `conversation-marks.json` written by builds before settlement and
never changes it, so a downgraded build still decodes its own pending changes.
Pins from the earlier per-host defaults key are replayed as pin changes on first
load and cleared once acknowledged. Startup reads prepend stored pending changes
to commands admitted during the read, preserving their order. Local saves wait
for that read and coalesce through one latest-state writer; `flushMarks() -> Bool`
retries a dirty revision and reports storage failure. One remote worker owns marks
reads and updates. `quiesce()` closes command admission, `drain()` joins admitted
acknowledgements, and `resume()` reopens admission after the drain.

`updatedAt` remains the provider's content-activity value for list discovery,
cache invalidation and page retention. `lastTurnCompletedAt` is separate optional
header metadata, persisted with the host's cached history. Codex completion dates
come from descending native `thread/turns/list` summaries through the existing
bounded history scheduler; no item hydration or thread resume is needed.
Completion reads bypass stale pages because `updatedAt` has only second precision.
Claude supplies the field in list/read/resume headers from root transcript terminal
stop reasons, interruption markers, or legacy turn-duration records. Child output,
metadata and file modification times are not completion evidence. Live
Codex `turn/completed` timestamps update the same cached value immediately;
Claude uses its transcript timestamp on the next header refresh so a gateway
receipt timestamp cannot disagree with the persisted provider event. History reads
recover completions missed while the app was disconnected. Failed completion reads keep a
known cached date and report incomplete coverage instead of substituting activity
or the current time.

### Conversation search

The iOS drawer, Mac sidebar and browser search configured catalogs. A gateway
can advertise its persistent `hostId` and a `conversationSearchOwnerId` through
`host/info`. Members of a mirrored fleet name the same owner, including the
mirror itself. Independently configured gateways search themselves. Each
distinct owner receives at most one keyword and one optional meaning request
per settled query. An offline owner leaves its scope with local title matches.
An empty, stale or partial reply never starts a second search against its peers.
The search destination and the host that owns a result are separate identities.
Keep verified origin mappings for disconnected hosts. Never infer an unknown
or ambiguous identity from a display name.

`ChatWindowModel.search` owns the native query through `ConversationSearchSession`.
⇧⌘F focuses the Mac sidebar field through `ChatCommand`. The ⌘K palette stays
separate. Query preparation, result mapping and section projection run off the
main actor. Superseding a query cancels its requests and prevents late publication.
Closing an overlay drawer suspends the search and freezes its results. Reconnects
can refresh a visible query but cannot restart suspended work.

Local titles appear without waiting for a gateway. Keyword search starts after
200 ms with up to eight distinct terms, 512 UTF-8 bytes and 50 results shared
between titles and messages. Meaning search starts after 600 ms of quiet with
the original phrasing up to 512 UTF-8 bytes and a limit of 20. It never delays
keyword results. Append previously unseen gateway titles after local titles.
Preserve provider order within a catalog. Derive sections from the current
replies rather than the order in which hosts answer. Keep repeated entries out
of each section and skip earlier sections' initial four titles and ten messages
when projecting later sections. Expanding one section therefore cannot erase
another section's rows. Scope presentation identity to section and address.
Probe conversations stay hidden. Retain at most 50 titles, 100 messages and
100 meaning matches. Additional-hit labels stop at “9+ more”.

Keyword `truncated` indicates unfinished search work. The separate `mirrorSync`
field describes the mirror's contact with each origin. A historical attachment
gap alone does not imply a failed sync. Keep available results through partial
coverage and surface failures of the meaning provider independently. Search
logs record section and rank on opening, never the query.

A result card keeps the root conversation address for its title, grouping and
deduplication. A message hit opens the exact `agentThreadId` destination supplied
by the gateway, or the card's thread when that field is absent, and sends its
item key to `sessions/locate` on the same host. Locate must return that exact
destination thread. Native Claude child hits point at the thread owning the
parent Agent call. Opening delegated threads uses the ordinary header and
parent navigation.
`GatewayHistoryService` reads the inclusive item cursor ascending through the
ordinary scheduler and cache, with metadata from the supplied turn cursor.
It resets one `HistoryWindow` at the located page and leaves the provider's
older and newer cursors in charge of subsequent paging. For Codex's turn-start
cursor, the service checks up to four more pages for a verified item and retains
only the chosen page. It can reveal a known turn when an item is unavailable.
Failed, expired and unknown locations use the normal conversation opening. A
cursorless turn can be revealed only when loaded. The resume task and history
read fences reject stale replies. The existing transcript scroll request centres
and highlights the target. An exact tool hit expands its existing action group,
and the find bar is seeded with the best matching term without taking keyboard
focus or issuing a competing jump.

Ask an agent starts an ordinary new chat with the query and asks it to use
its available conversation-search tools and return verified links. Every agent
already knows the link format, the cluster's host IDs and its own link from the
gateway's conversation-links context (`host-daemon-rs/AGENTS.md`). `ChatWorkspaceModel.openDeepLink(_:)` accepts
`remotecoder://chat/conversation?host=<hostId>&thread=<threadId>&item=<itemKey>` from both
transcript links and `ChatRootView.onOpenURL`, routing through `ExternalEventRouter` into the
single main window. The optional `item` uses the same locate path. The configured host must
resolve uniquely. An optional `draft` carries percent-encoded plain text. The native
iOS and Mac apps append it as a new paragraph in that exact conversation’s editable
draft and focus the composer. They never submit it or redirect it to a parent.
A link with an absolute, percent-encoded host path in `cwd` instead of `thread`
opens a fresh draft on that host. It cannot specify an `item`. The workspace
allocates a distinct draft even on cold launch when existing content may still
be loading. The directory belongs to that draft. Host selection and text
insertion use the same path as an existing conversation, with no host fallback.
Web uses the same fields in an
[HTTPS fragment](../web-client/README.md#incoming-conversation-links) so static
hosting needs no redirect, server parsing or draft storage. The browser handles
initial entry and hash changes through the same tab-local owner. It clears the
fragment before unlock and resolves the gateway UUID to a unique connected
browser host through `GatewayIdentities`. A cached identity alone cannot authorize
insertion. The workspace shares the navigation fence and item reveal with ordinary
selection and search. Like other browser drafts this assumes one active workspace.

## Agent input rows

[Gateway attribution](delegated-jobs.md#transcript-attribution) is display
metadata on the original input. Native and browser clients keep one expandable
row at that position, preserve raw text and member IDs, and use the delivered
body for copy and Find. A callback matches both host and thread. Agent inputs
occupy turn positions but stay outside human prompts, edits and change anchors.

Claude synthetic context has no user item and stays hidden. A copied or forked
item without evidence in its destination keeps the original presentation.
