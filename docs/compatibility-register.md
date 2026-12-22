# Compatibility register

Every compatibility path that remains in the tree, with its owner, the reason
it exists, and the condition that removes it. A path that is not listed here
must not exist; a new one is added here in the commit that introduces it.

## Visual readers

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| `POST /files/download` with `visualDigest` | `VisualDownloadRequest` (`files/mod.rs`), `HTMLVisualDocumentStore`, web `server/index.ts` | Both clients send it whenever the manifest route answers 404. That covered gateways before 4.82.0; today it only turns a removed visual into "no longer on its host" | Both clients read a manifest 404 as a removed visual and no older client connects; then drop the request from the gateway |
| Original document cache | Apple document store | Retained offline pages, test fixtures and old gateway fetches | Retire after the POST fallback is gone and the remaining cached HTML has migrated or expired |

## Claude family catalog fallback

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Built-in Claude families when the host reports no native Claude rows | `ClaudeModelCatalog.families` and the web client catalog | Older gateways and hosts without a router cannot report account-specific families | No supported gateway lacks native Claude rows: every rollback target reports them and Claude requires a router |

## App: state written by earlier builds

Removal package A2.5 (decision D4) deletes this whole group, and its tests, once
one launch on the phone has logged that each condition below holds.

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Legacy `ChatMessage` image/file keys and readable attachment text on checkpoint writes | `ChatMessage` (Core `Conversations/`) | Builds before sent attachment tiles require `imageAttachments`; rollback keeps known media and reads pasted text as plain text | No supported rollback build predates sent attachment tiles; old checkpoints remain readable until migrated or retired |
| Host-scoped state migration: legacy working directory, pins and session index adopted into per-host files | `HostScopedStateMigration` (`RemoteCoder/Services/Gateway/`), `ConversationIndex.legacyEntriesSynchronously`, `ConversationHeaderStore` synchronous read | The phone still holds unscoped defaults and files from before multi-host; named pins replay their names for schema 5 carry-over | `gateway.hostScopedStateMigrated` is set on the phone and those named pin changes are acknowledged |
| Unscoped pin key `codex.pinnedSessionNames` and the `hostID: nil` working-directory key | `ConversationPinStore.legacyStorageKey`, `HostPreferences` | Read only by the migration above; pins become named pin changes | The migration is removed and its named pin changes are acknowledged |
| Retired timeline cache read for local conversations | `LegacyConversationMigration`, `ConversationCheckpointStore.allowsLegacyMigration` | Old `conversations-v1` timelines keep local activity until a checkpoint exists | No v1 timeline remains on the phone; a remaining one falls back to gateway history, which is authoritative |
| Plaintext host list in defaults, removed after the protected write is read back | `HostStore.load`, `HostStore.hostsKey` | Hosts saved before the Keychain snapshot | Keychain `hosts-v2` exists on the phone |
| File-keychain `hosts-v2` item moved into the data protection keychain | `KeychainGatewayCredentials.migrateFileKeychainItem` (Core `Hosts/GatewayCredentials.swift`) | Mac builds before 3.24.1 saved hosts in the file keychain | Every Mac has launched 3.24.1 or later |
| Device snapshot without a host directory: its hosts join the synced directory with no edit time | `HostStore.load`, `HostDirectory.adopt` (Core `Hosts/`) | Devices saved hosts before iCloud host sync; adopting them unedited lets any explicit edit or deletion win | Every device has launched the host-sync build |
| Missing `transport` decodes as trusted network | `GatewayHostConfiguration.init(from:)` (Core `Hosts/GatewayHost.swift`) | Hosts saved before transports existed (LN7) | Every stored host has `transport` |
| Import of the unversioned marks replica | `ConversationMarksStore.load` and `storedFile(in:)` (Core `Conversations/Marks/ConversationMarksStore.swift`), `ClaudeHostStateMigration.migrateMarks` | Builds before settlement saved `conversation-marks.json` and cannot decode settlement changes, so the replica moved to `conversation-marks.v2.json` and the old file stays untouched for a downgrade. Imported pending named pins retain their names | Every target directory on the phone and the Macs holds `conversation-marks.v2.json`, imported named pins are acknowledged and no supported build predates settlement |
| Per-device favorites adopted as pending adds to the host's favorites | `HostDirectories.loadFavorites` and `DirectoryFavoritesReplica.init(legacyPaths:)` (Core) | Builds before favorites sync kept each device's favorites under `directoryPicker.favoritePaths.<host>`; adding them on the host unions every device's list. The key stays for a downgrade | The phone, the iPad and both Mac apps have launched the favorites-sync build |
| Session metadata stored as a bare array | `ConversationMetadataStore.load`, `SessionMetadataLocalState.legacy`, `ConversationMetadataService` | Settings files written before the versioned document | No host directory on the phone holds an array file |
| Session metadata schema 2 ISO dates | `ConversationMetadataStore.load` | Schema 3 stores native Date numeric values without losing fractional seconds; schema 2 imports its existing whole-second values | Every supported device cache uses schema 3 and no supported rollback build writes schema 2 |
| Thread headers without explicit agent classification | `ConversationHeader.init(from:)` | A saved relation proves child ancestry; a missing relation proves neither root nor unresolved success | Every retained header cache stores explicit classification and no supported rollback build omits it |
| Bare `new-chat` draft key and blank unsent-draft records | `ComposerDraftPersistence.adoptLegacyNewChatDrafts` (Core `Conversations/`) | Builds before unsent drafts kept one New Chat slot per host under `new-chat` and stored it even when blank; adoption re-keys a non-blank slot to `new-chat:<draft id>` and deletes blank ones | Every draft store on the phone and the Macs has opened once on the unsent-drafts build, no supported rollback build still writes bare `new-chat`, and `ClaudeHostStateMigration` no longer imports pre-migration draft stores |
| Composer drafts holding inline images | `ComposerAttachment.Content.legacyImage` (decoded from the `image` key) and `FileAttachmentImports.resume` (Core `Files/`) | Builds before photos-as-files saved composer images inline in drafts; resume uploads their bytes as a file in place so an unsent photo is not lost | Every draft store on the phone and the Macs has opened its drafts on the photos-as-files build and no supported rollback build writes inline images |
| Local error notices dropped on restore | `ConversationState.Item.isRetiredLocalNotice`, `ConversationState.restore` (Core `Conversations/`) | Builds before row-owned delivery errors saved a separate local agent row for each send or queue failure; nothing writes such rows now | Every checkpoint on the phone, the iPad and the Macs has been restored and saved on the row-owned delivery error build |
| Active-tasks activities without a `coordinatorID` attribute are retired at launch | `FleetLiveActivityPlan.restore` (Core `Notifications/`), optional `coordinatorID` in `RemoteCoderActiveTasksAttributes` | Per-host and host-less activities requested by builds before the fleet activity decode only with the field optional, so the new service can end them | No such activity is live on the phone; `coordinatorID` then becomes required |

## App: tolerance for older gateways and payloads

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Named pins on gateways below marks schema 5, and decoding persisted named pin changes | Native and web conversation marks replicas and sidebar actions | Old gateways use `pinName` as both flag and title. New clients retain the old menu, naming and title behavior there; saved named changes are sent unchanged so their names survive an upgrade. On gateway rollback, pending nameless pins are dropped so later changes can proceed. Older app builds cannot decode a replica containing a pending nameless pin; on app downgrade they set it aside and reload gateway marks | No supported gateway is below schema 5, no stored or retired replica contains named pin changes, and no supported rollback client can create them |
| `changes/summary` returns MethodNotFound on an older gateway | `ChangeSummaryModel` | A new app shows no pill until that gateway updates, logging once per model and retrying on later refresh demand | Every configured gateway and supported rollback provides `changes/summary` |
| Metadata reads returning full `entries` without a snapshot `revision` | `ConversationMetadataSnapshot`, `ConversationMetadataService` (Core `Conversations/Metadata/`) | Gateways before conditional metadata reads ignore `knownRevision` and always return the whole map; the client accepts that authoritative map and keeps its validator absent | Every configured gateway and supported rollback returns content validators; then require a revision on full reads |
| Gate `audioEligible` and ordered `rcDictation` parts on `dictationAudioV1` | Native and browser gateway clients, Codex initialization | Older peers reject unknown fields or silently discard the text paired with audio | Retire the handshake gate once all supported peers and rollbacks understand paired input. Keep per-model capability checks. |
| Omit `everyone` from `dictation/host/result` unless the connection's `daemon/ready` advertises `capabilities.dictationEveryone: true` | `GatewayClient.sendBrowserDictationResult` (Core `Gateway/`), `gateway/transport.rs` | Older gateways deny unknown result fields, so a filtered dictation would be refused and the browser would fall back to the relay with every voice | Every configured gateway and supported rollback advertises the capability; remove the gate |
| Omit `$/cancelRequest` unless the connection's `daemon/ready` advertises `capabilities.cancelRequest: true` | `GatewayClient.abandonPending` (Core `Gateway/`), `gateway/transport.rs` | Older gateways pass unknown notifications through to Codex and do not cancel gateway-owned reads | Both configured gateways and every supported rollback advertise cancellation; remove the capability gate |
| Missing `agentOwnersCoverage` means complete ownership | `CodexGatewayDaemon.ActiveTurnsResponse`, `TurnRegistry.apply` | The GUI test host can still run a gateway predating discovery coverage during catch-up | Both gateways and every supported rollback send `agentOwnersCoverage`; make the field required |
| Claude content subscriptions unavailable on an older gateway (`-32601`, or its dispatch decoder’s `-32600`) | `GatewayClient.ContentSubscriptionState.unsupported` (Core `Gateway/GatewayClient.swift`) | A new app must initialize and load history against the live 3.37.0 gateways; the older gateway keeps full content fanout. Probe once per connection and retry only on reconnect, while subscription state stays explicitly unsupported | Both configured gateways and every supported gateway rollback provide `conversation/subscriptions/set`; no supported app-to-gateway pairing can reach the older decoder |
| `antigravity/quota/refresh` unsupported on an older gateway (`-32601`, or `-32600` after it forwards the unknown method to Codex) falls back to `antigravity/status` | `GatewayClient.refreshAntigravityQuota` (Core `Gateway/GatewayClient+Threads.swift`) | Gateways before Gemini quota answer only `antigravity/status`, which has no `quota`, so Accounts shows "Quota not reported" and the ring stays hidden | Every gateway in the fleet and every supported rollback runs a release with Gemini quota |
| Antigravity thread IDs classified in their own `conversation/agents/classify` batches | `GatewayHistoryService.classifyAgents` (Core `Conversations/History/`) and the web `ConversationAgentClassifier` | Gateways before 4.44.0 refuse classification for any batch containing a Gemini ID; a separate batch keeps Codex and Claude ancestry and leaves only Gemini rows unresolved | Every configured gateway and supported rollback runs 4.44.0 or later; then classify all providers in shared batches |
| Fall back to `PUT /conversation/provider` for conversation route changes when the gateway does not advertise `daemon/ready.capabilities.conversationRoutes` | Native `RouterAccountDirectory` and web `AccountUsageStore` | Older gateways use the HTTP write and do not accept route-only `conversation/settings/update` requests | Every configured gateway reports `conversationRoutes`; remove both clients' HTTP fallback |
| A completion notification without an event id renders but never enters the delivery ledger | `ForegroundNotificationPresentation.Ledger`, `TaskCompletionNotificationPayload.presentationID` | Payloads from before event ids | Both gateways run the phase 10 build and no such payload is pending |

## Gateway: tolerance for older apps

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| `conversation/subscriptions/set` with only `threadIds` | `ContentSubscriptions` and gateway chat observation | `rc-gateway` and three isolated probes still subscribe to Claude threads without cursors. Apps and the web client send the cursor form | `rc-gateway` and the probes send cursors. See [model switching](model-switching.md#observe). |
| `thread/start.acceptProviderFallback: true` opts into cross-harness admission; absence keeps the selected harness | Gateway new-thread admission; `GatewayClient.startThread`, web `TurnDispatcher`, shared CLI `turns.py` | Voice and Gemini starts never opt in, and a caller without the field cannot adopt a thread from another harness | Voice and Gemini starts name their restriction another way; then remove the field from the gateway and clients together |
| `retiredClaudeAccountIds: []` in `GET /accounts` | `accounts/snapshots.rs` | `AccountModels.swift` and the web `execution-context.ts` refuse a directory without the key, although nothing reads the values | Both clients decode a directory without it and no client older than that change connects |
| Flat thread header `parentThreadId` for a parent tag on this host, null for remote parents and promoted roots | `apply_parent_tags` (`gateway/cluster/parents.rs`) | The web client reads only the flat field; native clients read `parent: {hostId, threadId}` or null | The web client reads `parent` |

## APNs broker rollout

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Omit `relevance_score` unless `/healthz` confirms support | `PushBroker.supports_live_activity_relevance` | Older AgenTTY brokers reject unknown request fields | Every supported broker and rollback accepts relevance scores |

## Gateway: consumers other than the apps

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Full Claude content fanout until a connection first sends `conversation/subscriptions/set` | `gateway/subscriptions.rs`, connection-owned `ContentSubscriptions` | `rc-gateway`, agent-calls and other command-line watchers observe Claude without a subscription set | Every gateway client sends the set, including an explicit empty set when observing no thread |
| `gapBefore` in `daemon/replayNotifications` results | `ReplayPage` (`notifications/history.rs`) | The web client (`conversation-session.ts`) decides on it whether replay has a gap | The web client derives the gap from `epoch` and `throughSequence` |
| `calls/host` | `gateway/calls.rs`, `rpc/dispatch.rs` | `agent-calls/agent_calls/cli.py` still resolves the call host through it | `agent-calls` stops calling it |

## Gateway: durable state and files from earlier builds

Each removal needs a read-only check on every gateway host first; a host restored from
an old backup keeps its item until the check passes.

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| `account: null` in the Claude restart journal | `Journal` (`providers/claude/restart.rs`) | Gateways up to 4.92.x write and require the key, so an upgrade or rollback with an interrupted Claude turn keeps its recovery | No host retains a gateway at 4.92.x or earlier; then drop the field |
| Codex packages under `packages/standalone` for homes that already use them | `providers/codex/package.rs` | An existing home keeps its namespace instead of moving | No enrolled home uses `packages/standalone` |
| Synthetic turn id `claude-turn-<n>` for history rows without an index identity | `providers/claude/projection.rs` | Sessions recorded before the identity index | No indexed session lacks row identities, or those sessions are re-indexed |
| Transcript reader accepts `parent_tool_use_id` as well as `parentToolUseID` | `activity/external/claude.rs` | Claude CLI versions write either spelling | The supported CLI range writes one |

## Tools and other repositories

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Older token files and replay fields in esmalib and the private operator configuration | esmalib reader, `automation_service`, `codex-threads` (other repositories) | They worked with a gateway on either side of the upgrade | No host retains a gateway at 4.92.x or earlier; each in a focused commit in its own repository |

## Adopted history invalidation

Host/account adoption is roll-forward only. Its `history` invalidation row retains
local checkpoint records in schema 1 until authoritative history is saved; older
apps treat this unfamiliar marker as unreadable and preserve the exact database
in recovery, but cannot display those local records normally after a downgrade.
Use a reader supporting `history` for stores that have completed this adoption.

## Planned checkpoint database rollout

This path is not active; checkpoints still use schema 1. The deferred schema-2
PR must introduce the reader before enabling its writer.

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Planned schema-2 checkpoint reader with a schema-1 writer, followed by schema-2 writes in a later release | `CheckpointDatabase` | Rollback, preview and branch builds must read every canonical checkpoint without stranding unique local records in recovery | Enable schema-2 writes only after every supported rollback/install consumer reads schema 2; remove schema-1 migration only after all retained databases are migrated or explicitly retired and no supported writer creates schema 1 |

## Generated-image history

The managed app-server injects `passthrough_image_store`, whose inline attachment
store always returns image bytes, so generated-image history retains `result`.
Current Swift clients require that inline field. Changing the injected store to
produce `fileId` requires client support before enabling that writer.

## Inline HTML visual history

- `remotecoder_visual_reply_v1` reads as ordinary message text in native and
  web history. Remove once retained history and active Codex declarations no
  longer contain or advertise the marker.
- Publications without `rcVisual.marker` keep their original tool position.
  Drop automatic placement only after history contains no such publications.
- `window.remotecoder.sent` returns constant null. Remove once retained pages
  and active Codex tool declarations no longer refer to it.
