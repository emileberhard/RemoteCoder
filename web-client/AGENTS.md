# RemoteCoder web client

The browser follows the native ownership vocabulary while keeping browser
transport, storage and rendering independent of Swift. `Workspace` is the
UI-facing coordinator; import types from their owners, without barrel files.

The bridge owns short-lived visual file grants bound to one version, host and live
session. Only that read route accepts opaque frames. Never expose a gateway
credential to a page or reuse cached bytes without rechecking the grant.

## State owners

All paths below are under `src/workspace/`.

| Module | Owns | Native counterpart |
| --- | --- | --- |
| `workspace.ts` | Selection and navigation fences, snapshots, paced publication, cross-owner flows | `ChatWorkspaceModel` plus the single browser window's selection |
| `host-services.ts` | Exact execution contexts, connection lifetime, history/catalog/account reads and feature transport | `ExecutionTargetRegistry`, `ChatTargetModel`, `HostServices`/`HostDirectories` |
| `host-presentation.ts` | Host problem lines with last-seen time and the drawer's unavailable predicate | `HostPresentation` |
| `cluster-model.ts` | Cluster listings per host, persisted join/remove pairs (256) and their retry | `ClusterModel` |
| `keyboard-shortcuts.ts` | Device-local command shortcut overrides (cleared or rebound), validated on restore | `ChatKeyboardShortcuts` |
| `host-versions.ts` | Independent physical-host version reads, three concurrent reads, retirement fencing | Gateway version refresh |
| `account-usage-store.ts` | One acknowledged account document for catalogs/rings, foreground refresh, Claude inventory and routing | `AccountDirectory`, `AccountUsagePresentation`, `ClaudeRouterAccounts` |
| `conversation-marks.ts`, `conversation-marks-store.ts` | Native predicates and exact-target durable marks replicas | `ConversationMarks`, `ConversationMarksReplica`/`Store` |
| `conversation-projects.ts` | Gateway-authoritative remote/repository/directory identities, bounded to loaded history | `ProjectIdentity` and project resolution |
| `conversation-activity.ts` | Managed/external activity coverage and delegated work rollup | `ConversationActivity` |
| `conversation-sidebar-model.ts` | Host metadata lifetimes, 32 question interests, held drawer ranks and projection memoization | Web coordinator for native sidebar inputs and question reads |
| `conversation-sidebar-projection.ts` | Pure rows, sections, ranking, filters, grouping and row caps | `ConversationSidebarProjection`/`Sections`/`Arrangement` |
| `conversation-drawer-preferences.ts` | Local folds/filter preferences and per-window reveals/query | `ConversationDrawerPreferences` plus window arrangement |
| `host-directories.ts`, `directory-picker-model.ts` | Physical-host favorites/home and a captured picker tree lifetime | `HostDirectories`, `DirectoryPickerViewModel`/`DirectoryTree` |
| `favorite-folder.ts`, `working-directory-path.ts` | Favorite titles/identities and home-relative paths | `FavoriteFolder`, directory path formatting |
| `context-window-usage.ts` | Last-request token usage and composer fill thresholds | `ContextWindowUsage` |
| `command-palette-search.ts`, `search-text.ts` | Folded token matching and stable ranking, shared drawer text folding | `CommandPaletteSearch` and native localized search |
| `conversation-sidebar-navigation.ts` | Visible neighbors and circular question-first attention traversal | `ConversationSidebarNavigation` |
| `conversation-header.ts` | Header decoding, native ancestry and drawer classification vocabulary | `ConversationHeader` |
| `conversation-agent-classifier.ts` | Coalesced, host-scoped ancestry reads in batches of 200; warnings preserve unresolved entries | `GatewayHistoryService.classifyAgents` |
| `conversation-sessions.ts` | Bounded session admission/eviction, conversation header resolution and serialized gateway content subscription intent | Native `ConversationSessions`; unlike `RecentConversationCache`, retains owners rather than presentation copies |
| `conversation-session.ts` | One transcript, bounded rows, rendering revisions, history/observation barriers, activity, questions and queue replicas | `ConversationSession`/`ConversationState`, `HistoryWindow`, `QuestionReplica` |
| `composer-draft-store.ts` | Draft revisions, retention and browser persistence | `ComposerDraftStore` |
| `drawer-undo.ts` | Single-use action undo and its five-second deadline | `DrawerUndo`; web owns the deadline with the action |
| `turn-dispatcher.ts` | Send/preparation admission, captured dispatch, durable receipts and steer recovery | `TurnDispatcher.Submission` and session delivery state |
| `attachment-uploads.ts` | Pending composer uploads per captured draft: four concurrent with a waiting queue, resumable 60 MiB parts with progress, automatic pause/backoff/resume on interruption, failure/Retry, abort and gateway discard on removal/dispose | `FileAttachmentImports`, `UploadStaging` |
| `conversation-metadata.ts` | Per-context acknowledged `conversation/metadata` map, a browser-persisted outbox of picker edits (200 bound), conflicts kept until Keep local/Use saved, and the sync error behind Retry | `ConversationMetadataService` |
| `provider-health.ts` | Per-host provider health decoding (absent stays unknown), impaired models, composer warning copy and working providers for new-chat defaults | `ProviderHealth` |
| `turn-stops.ts` | Per-conversation Stopping state, reopen after a still-running refresh, and one dismissible stop failure | `TurnStops` |
| `conversation-settings-selection.ts` | Model visibility/defaults and serialized picker updates/rollback | `ConversationSettingsSelection` |
| `synced-preference-exchange.ts` | Browser preference listeners and per-host exchange lifetime | `SyncedPreferenceExchange`; value merging stays in `src/preferences.ts` |
| `inline-pasted-text.ts`, `user-message-text.ts` | The prompt envelope codec (v2 pastes, literal text, visual contexts and replies) and user-message decoding with legacy v1 pastes and attached files | `InlinePastedText`, `UserMessageText` |
| `visual-pages.ts`, `visual-context.ts` | Each visual's saved state (bounded cache, fenced reads, serialized writes, change delivery), recorded script errors, Ask to fix and its page's send and run; the draft's Point pins and their `remotecoder_visual_v1` encoding; `platform/visuals.ts` hands each created frame one `MessageChannel` port after its first ready message from that window with an opaque origin, and gates send on transient user activation | `VisualStateStore`, `ChatScreenModel.pageChannel` |
| `load-state.ts` | Unread/loading/failed/ready result vocabulary | Native explicit coverage states |

The split isolates existing invariants rather than introducing a shared mutable
workspace context or a second event pipeline. Concrete collaborators and narrow
callbacks connect the owners. A native actor/threading model is not replicated
on the browser's single event loop. Multiple browser windows or persistent
offline transcript caching would require revisiting selection and retention.

`src/protocol/agent-provider.ts` owns thread-provider classification for
threads without a conversation header; `codexDesktopLink` lives beside
`Address` in `protocol/boundary.ts`.

Only the agent branch of rcInput is a verified agent row. Render automation
and XML on ordinary prompt rows with original content and actions intact.

## Conversation switching

On a host whose `daemon/ready` reports `capabilities.conversationSwitching`,
`src/protocol/conversation-switching.ts` decodes the gateway's conversation
header, turn markers and input receipts, and the header is the only provider
authority for its thread. `conversationHeader()` folds `thread.rcConversation`
into `ConversationHeader.switching` and derives provider, model, effort and
route from its selection; read a thread's provider through the header
(`threadProvider`, `replaysFromGatewayHistory`, `forksAtTurnBoundaries`,
`subscribesToGatewayContent`) rather than its id prefix. Sending, steering
and confirming inactivity also require activity coverage of the selected and
running harness. Resolved and notified headers apply at an equal or newer
revision, through `HostServices.applySwitchHeader` and
`ConversationSessions.acceptSwitchHeader`, which reload a session whose
observation mode changed; a list summary at the same revision never replaces
them. A live turn start or completion on a switched chat rereads its header
through `ConversationSessions.rereadSwitchHeader`, where the latest read wins.

- Header actions gate operations: `allowsAction` is false for an unlisted
  action, true for a listed one on a switched chat, and otherwise leaves it to
  the harness. `Workspace.supports` maps fork, compaction, voice, changes and
  queue onto them, and a refused operation says `actionUnavailable`. A fork
  takes its identity from the returned thread. Turn and item forks of a switched
  or Gemini chat need `host/info.antigravityItemFork`. Edit as Fork in a switched
  chat drafts with the model that answered (`HostServices.answeringSelection`), and
  `TurnDispatcher.chooseInFork` saves the draft's choice in the fork before its
  first input. Only an unswitched Codex chat
  offers the desktop link.
- The picker, including Voice Mode's for harnesses that support voice, lists
  every harness for a chat whose header allows `switch` and saves through
  `conversation/settings/update` with `expectedRevision`. A save sends nothing;
  a transport failure resends the same request id, and a conflict adopts the
  returned header and restores the saved selection.
- A switched chat sends through `conversation/input/submit` with the user
  message id as `inputId`: start uses `ifActive: "queue"`, an explicit steer
  uses `ifActive: "steer"` with `expectedTurnId` and never becomes a start.
  Pending receipts, and a submit whose acknowledgement was lost, are read back
  by `conversation/input/read` within a bounded window; `missing`,
  `inactiveUnknown` and unknown outcomes stay uncertain and are never resent.
  `unknown` with reason `evidenceUnavailable` is uncertain at once; `wait`
  with that reason is not sent. Rows show the receipt's optional `message`,
  else a local explanation, never a reason code. The header's
  `inputHold.message` shows as a composer notice with no retry control.
  Explicit Queue keeps `thread/queue/*`.
- Capable hosts take `conversation/subscriptions/set` for every
  gateway-observed chat, not only Claude ids. `HostContext.notificationCursor`
  follows the connection's ready epoch and `rcSequence`; a ready session on
  that connection keeps it as its resume cursor at disconnect. On reconnect
  `ConversationSessions.resume` sends those cursors, buffers live frames, pages
  `daemon/replayNotifications` for each chat up to the returned watermark, then
  applies buffered frames above it. A resync, epoch change, gap, skipped
  notification or a row still streaming after replay reloads the chat instead,
  because replay carries no deltas.
- Switched chats show a transcript divider before each turn carrying
  `rcSwitch`; partial or unavailable context coverage is called out.
- An automation bound to a chat shows whether it follows, overrides or is only
  attached to the chat. Every bound rule that does not follow can adopt it:
  adoption resolves the chat header and sends `followChatRequest`,
  `automations/set` keyed by the primary rule's id and revision, with
  `data.follow_chat.rules` naming every adopted rule. The panel confirms one
  rule or every rule of that chat that does not follow yet. Inventories it loads feed
  `LinkedAutomationIndex`, so the composer names linked automations and offers
  the same confirmed adoption. A follow-chat rule's editor shows the chat's
  resolved model, its last known one or unavailable, and opens the chat.
- The demo fixture advertises switching and has one switched chat.

## Invariants

- Browser dictation owns capture, local recovery and fallback. Host failure,
  including an unknown deadline outcome, falls back with the original blob.
  Aborting a host transcription cancels its exact gateway request.
  See `docs/browser-dictation.md`.

- Address keys preserve physical host/account identity; binding checks also
  require the exact enrollment generation. Retired connections cannot publish
  late events into replacement state.
- Only a session mutates its conversation. Replace row objects when changing
  content, delivery, Markdown or prefix authority; React may retain older rows.
- `activeTurnId` is a string for known running work, `null` for authoritative
  idle, and `undefined` for unknown. Unknown never authorizes a second turn.
- Subscribe/checkpoint receipts fence buffered events. Claude deltas require a
  contiguous live prefix; historical text alone grants no prefix authority.
  `rcClaudeLive.sequence` counts upstream events, which can emit zero or several
  notifications. Use it only against the fixed history checkpoint watermark;
  neither skipped nor repeated marker numbers prove a transport gap.
- Receipts and drafts are persisted before dispatch. Lost acknowledgments are
  uncertain and never automatically retried. A steer acknowledgment proves
  admission; only its canonical client identity confirms consumption.
  If that exact reply ended before admission, keep or restore the original
  content and attachments alongside newer edits. Save before removing the
  receipt and never convert the refusal into a turn start.
- Acknowledgments clear only the captured draft revision. Existing conversation
  headers own their cwd; choosing another folder preserves the old draft.
- Marks remain unknown until an acknowledged full read. Pending changes persist
  before dispatch; acknowledgments remove only captured pending IDs. Retain
  newer per-thread revisions and the maximum read baseline. Pending marks are
  bounded at 2,000 with batches of 500; overflow rejects the new change.
  Undecodable saved marks move to one bounded quarantine slot before fresh
  reads; failed quarantine preserves the original and blocks dispatch.
- Completion, creation and recency timestamps have separate meanings. Missing
  time cannot become zero or the browser clock. Questions use canonical pending
  inventory and unseen request times; activity coverage never invents idle.
- Drawer mode syncs only `conversationDrawer.mode`; unread-only and folds stay
  local. Open drawers hold ranks until settlement marks change. Projects use
  gateway identities, group remote repositories across hosts, and show five
  rows initially. The Settled shelf starts folded, expands ten rows, then 25.
  Reveals reset on closed-to-open transitions, not focus recapture. Draft edits
  own their timestamps; unknown historical times sort after known ones.
- The UI calls `publishSeenCompletion()` only for a ready, visible and
  uncovered transcript. Per-thread Mark Read uses its last completion, while
  Mark All Read advances the wall-clock baseline. Batch settlement owns a
  single-use five-second undo that restores captured pin and unread state.
  Discard undo restores the saved draft and reopens its prior active location.
  Both return one Unix-millisecond `expiresAt`; expired undo throws.
- Directories/favorites belong to a physical host across account enrollments.
  Picker replacement cancels its reads and fences late folder selection.
  Preserve bounds: 100 favorite operations, 4,000 tree nodes, eight reads.
- Usage keeps absent windows distinct from zero remaining, deduplicates verified
  identities, and follows the exact selected context. Only native five-hour
  run-out projections produce an inner arc. Claude samples stale after 900 s.
  Explicit usage checks bypass automatic reuse and share one route per verified account.
  `HostServices` owns the account store; catalogs and rings derive from the same
  acknowledged document. Both providers expose explicit read coverage, separate
  from stale retained values. One foreground timer refreshes every 120 s; browser
  visibility owns start/stop, while uncertain preference readback survives it.
- Preferences merge newest per key. Picker updates serialize per conversation,
  and rollback uses confirmed settings without overwriting a newer selection.
- Live title notifications replace the exact host's cached and open headers;
  older reads cannot erase a title received while they waited. A prepared
  conversation gets its preview only when its first message is dispatched.
- History retains definitive agent ancestry across refreshes. The drawer uses
  `isDelegatedAgent` from `conversation-header.ts`: native subagents and known
  child relations stay with their parent; unresolved classifications remain
  visible. Classification warnings are separate from history-read failures.
  Automation-purpose threads use their own locally foldable Automations section
  before Settled, regardless of settlement state. Pinned automations appear only
  in Pinned; all automation rows show their purpose icon. Collapse/Expand All
  includes every foldable section in both drawer modes.
  Pins retain real headers within the 500-entry cap. Missing pins recover by
  exact context/thread, at most 32 reads per pass, with 30–600 s failure cooldown.
  A missing pin is absent from the drawer until its header loads.
  Selected and live headers outrank pins; exact session reads enter the same
  header source used for selected row actions. One context-owned timer retries
  failed pins at the earliest cooldown and cancels on retirement or disposal.
  Overflow and unavailable headers report separate recovery coverage. History
  coverage is ready only when every requested provider list succeeds.
- `WorkspaceEntry` owns the tab's pending conversation fragment and saved
  selection. Explicit links supersede restoration. `Workspace` fences navigation
  and checks the live gateway identity and direct input before draft insertion.
  Never dispatch linked content or substitute a host, enrollment or parent.
- Agent parent/child navigation belongs to `Workspace`. It commits after the
  child loads; failed or superseded nested opens preserve the committed route.
  Other selections clear it on commit. Check navigation fences again after
  loading, immediately before committing an open or return.
- Preserve the existing bounds: 24 contexts, six sessions, 240 rows/8 MiB per
  transcript, 500 history entries, 200 models, 32 drafts, 64 receipts and
  4 MiB/8192 buffered events. Live publication is paced at 80 ms.
- `dispose()` cancels owned listeners, timers, connections and conversation
  reads, flushes drafts and disposes rendering. Feature subscribers release
  their subscription on unmount.
- `Workspace.filePreviews` serializes file preview reads per physical host, with 24
  waiting reads and a 32 MiB limit per file. Visibility cancels queue admission
  and releases blob URLs; busy host responses retry within the same owner.
- Frontend build identity comes from `/build-id.txt`, independently of the
  bridge revision. An available update offers Reload after flushing drafts;
  API responses never reload a page that may own speech or other live work.

Use the fake RPC/storage owners in `tests/fixtures/workspace.ts` for state tests.
Keep race and recovery assertions at `Workspace`'s public boundary; tests are
grouped by the owner whose contract they protect. Never send real prompts or
change real host preferences to verify a refactor.

Run `bun run format`, `bun run check`, `bun run typecheck`, `bun test` and
`bun run build` in this directory.

The macOS web deploy owner stages a verified candidate and preserves an immutable
snapshot of the current release and its Bun. It does not switch the service.
Activation and rollback require a bridge owner that fences admission to the
exact service generation, preserves calls and turns, and recovers interrupted
cutovers before pruning. Remove the legacy snapshot path once that cutover and
its retained rollback are accepted.

## UI

`src/ui/` mirrors the native `RemoteCoder/UI/` tree (`chat/`, `conversations/`,
`settings/`, `accounts/`, `agents/`, `automations/`, `directory-picker/`,
`design-system/`); `ui/chat-root.tsx` plays `ChatRootView` and `main.tsx` only
composes. Before adding or changing a surface, read its native view and reuse
its structure and vocabulary. Add browser-only affordances only for a browser
reason; native has no shell-command dialog, files browser or starter cards.

- Components read the workspace through `useWorkspace()`, `useSnapshot()` and
  `useRun()` from `ui/workspace-context.tsx`, the analogue of the SwiftUI
  environment. Do not pass the workspace as a prop or keep module globals.
  Two module stores predate this rule because their state must outlive the
  panel: feature-action receipts in `ui/remote-operations.tsx` and open
  automation drafts in `ui/automations/automations-panel.tsx`. Move them into
  a workspace owner rather than adding a third.
- Components own presentation state only: open dialogs, tabs and menus. Domain
  state and derived projections such as drawer sections, marks and usage come
  from the workspace owners above.
- Use the shared pieces in `ui/design-system/`: `Dialog`, `Menu`/`MenuItem`
  (popover API), `useAnchoredPopover`, `useContextMenu`/`ContextMenu` (right
  click and touch hold), `IconButton`, `HostPicker` and `ProviderMark`.
- Check layout at 1440, 402 and 360 CSS px with no horizontal overflow.
- Icons come from `lucide-react`; SF Symbols are licensed only for Apple platforms.
  For a surface the native app has, use the Lucide glyph closest to the SF Symbol
  its native view uses, including its fill: `arrow.clockwise` is `RotateCw`,
  `arrow.triangle.branch` is `Split`, `plus.forwardslash.minus` is `Diff`.

## Browser parity

`ConversationSession` retains pages with their opaque older/newer gateway
cursors. It evicts whole pages away from the requested edge, never the page
being requested. A historical window keeps live output outside it; returning
to the tail renews the observation checkpoint. Live eviction exposes a reload
edge, and unavailable history stays explicit. Reads coalesce and late results
must still match their controller and cursor. Initial and edge reads share
capacity-aware page admission. A send requiring a tail refresh needs explicit
refresh success and a ready, current observation. Local submissions retain their
receipt protection and release their counted bytes when removed.

`reply-edits.ts` projects completed writes per turn. Keep `rcBashEdits` on
the command and use at most one `rcShellEdits` per turn across pages and live
notifications. Never infer authorship from observed paths. The reply review requests
that exact turn and keeps its drafts apart by turn and edit identity. It never
selects a stored comparison or follows a later turn.
`conversation-changes.ts` owns native changes decoding, patch positions and
review-comment formatting. Changes views use the existing schema-4 marks
owner. With no override, follow the full marks read's `defaultChangesView`
(the current or newest turn). Its absence means Branch on older hosts. The review lists every file,
foldable. `changes.worker.ts` prepares its rows off the main thread with
`change-review-preparation.ts` (status, hunk gaps, highlighting from
`highlighting.ts`, word emphasis) for at most 10,000 patch lines; later files
show a budget notice. Rendering starts at 2,000 rows and grows by 2,000.
Line comments are drafts anchored to comparison, checkout, path, side and line;
they survive file and comparison changes, list as Comments on Lines Not Shown
when off view, and `Workspace` keeps one conversation's unsent drafts across
closing until another review writes its own. Add Comments appends one grouped
prompt to the captured conversation's existing draft and never sends.

File previews share the workspace's bounded queue. Text preview is capped at
512 KiB, Markdown at 2 MiB (rendered by a worker the mounted preview owns, with
a Source toggle); images and PDFs at 32 MiB. HTML loads only through the
bridge's sandboxed `files/html` document; other files read the gateway's
metadata header and cancel the body. The mounted preview owns cancellation and
blob URLs. Markdown host images admit only in completed content, at most 16 per
block, through the same image owner. File links preserve the exact host and
optional line target. Dialogs use the shared body portal. Browser PDF embedding
requires `frame-src` and `object-src` blob admission in the static host policy.

`timeline-segments.ts` gathers each turn's viewed images (`imageView` retained or
original paths and MCP/dynamic `rcMedia` `image/*`) into one photo group keyed by
its turn and preceding boundary. Their tool events stay in the timeline ahead of
the group; unrelated activity, visible narrative, visual placements, compaction,
documents and turn ends flush it, and silent rows and pending steers do not.
Occurrences are the item id plus the original media index, so repeated paths stay
distinct, and search reveals any member through the group anchor. The
transcript-owned `PhotoImages` shares one read, decode and blob URL per host path
across strip, overview and viewer, admits four reads into `filePreviews` with
gallery requests first, and aborts and revokes when the last consumer leaves.
`Transcript` owns the open gallery's snapshot and closes it on conversation
switch; dismissal lands on the current tile by data attribute or fades when it is
gone. Adjacent sent photos wrap as chips; Markdown and generated images keep
their own preview.

The staging retention owner also pins `frontend-current` and `frontend-previous`
releases within its existing total budget. After verifying a static frontend
publication, `scripts/deploy.py record-frontend <full-revision>` records the exact
staged artifact without changing any backend pointer. Record an existing
frontend before its first later stage so its lazy chunks and rollback survive.
