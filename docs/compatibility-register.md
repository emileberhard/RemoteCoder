# Compatibility register

Every compatibility path that remains in the tree, with its owner, the reason
it exists, and the condition that removes it. A path that is not listed here
must not exist; a new one is added here in the commit that introduces it.

## Visual readers

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Standalone HTML by digest and legacy file POST | Gateway visual store, Apple document store and browser bridge | Older readers only understand HTML and earlier gateways lack manifest routes | Drop the POST fallback and stop writing standalone HTML after every supported reader and rollback target handles bundles. Keep reading retained HTML until it ages out |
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
| Legacy `conversation/subscriptions/set` with only `threadIds` | `ContentSubscriptions` and gateway chat observation | Older clients subscribe to Claude threads without cursors. Capable clients send the cursor form for gateway-observed chats. | All supported clients and rollback builds send cursors on switching-capable hosts. See [model switching](model-switching.md#observe). |
| `searchTerm` on `claude/thread/list` | Claude thread listing and its filtered cursor | Released apps send this filter when searching conversation headers | Every supported app and rollback uses `sessions/conversations/search` on capable hosts and has retired the header filter |
| Legacy `name` on `pin` | `conversation_marks.rs`, pending rename drain | Older clients and persisted changes submit a name; schema 5 pins immediately and durably queues its carry-over instead of blocking later marks | No supported client or persisted replica sends named pins and no queued carry-over remains |
| Discovery-only `changes/checkouts` | `Gateway::changes_rpc` and shared checkout discovery | Apps before multi-checkout summaries still make the two-call discovery/read sequence | Every supported app and rollback uses `changes/summary` |
| Metadata reads without `knownRevision` always return full `entries`, with an added `revision` | `ConversationMetadataStore::read`, `Gateway::metadata_rpc` | Older apps require a full map and ignore the extra field; only a matching opaque validator opts into explicit `unchanged` | Every supported client and rollback sends conditional validators and handles explicit unchanged snapshots; unconditional reads may remain useful for cold starts |
| `thread/start.acceptProviderFallback: true` opts into cross-harness admission; absence keeps the selected harness | Gateway new-thread admission; `GatewayClient.startThread`, web `TurnDispatcher`, shared CLI `turns.py` | Older clients cannot dispatch or persist a returned thread from another harness. Opted-in clients adopt its actual identity and settings; existing threads and Voice never opt in | Every supported client and rollback handles cross-harness admission, including actual model/effort readback; then the gateway may remove the compatibility gate and clients remove the field together. Voice remains excluded |
| Per-host `liveActivity` tokens, `daemon/liveActivity` and `daemon/liveActivity/changed` | `TokenKind::LiveActivity`, `ActivityPayload::local` (`push/mod.rs`), `Gateway::broadcast_live_activity_loop` | Released apps keep one activity per host and read its initial content there; new apps register only `fleetActivity` with their coordinator | The iPhone and iPad run a fleet build and no supported rollback app registers `liveActivity` |
| `X-RemoteCoder-Agent-Providers: antigravity` opts a client into Antigravity model rows, threads, notifications, replay, `daemon/activeTurns` entries and `capabilities.antigravity` | `ClientTx.antigravity`, `antigravity_route` (`rpc/dispatch.rs`), `ReplayRequest::including_antigravity`; `GatewayClient` sends the header | Released apps and the web client decode only Codex and Claude, so an Antigravity row or thread would break their model list and history | Every supported app, web client and rollback decodes the Antigravity provider; then the gateway serves it to every client and the header is removed from both sides |
| The default Antigravity opt-in projects one Neon model row and keeps effort present, with conversation route capability and turn route metadata omitted | `ClientTx.antigravity_routes` and the Antigravity response, live notification and replay projections | App 4.46 sends only `antigravity`. Current native clients and the browser bridge also send `antigravity-routes` | Every supported app, browser bridge and rollback uses the route-aware contract |
| `PUT /conversation/provider` calls the same route writer as `conversation/settings/update` | `http/claude_accounts.rs` and `gateway/conversation_routes.rs` | Released app and browser clients still write Claude and Codex overrides over HTTP | Every supported client and rollback writes routes through the RPC |
| Agent rows for Antigravity jobs report `openConversation: false` to a client without the Antigravity opt-in | `withhold_antigravity_conversations` (`gateway/rpc_methods.rs`) | Released apps and the web client cannot decode an `antigravity_` conversation, so opening the job's row would break their history | The header row above is removed |
| Bare `gemini-4-neon` accepted as the model of an Antigravity-routed `thread/start` or `turn/start` | `Antigravity::validate_model` (`providers/antigravity/provider.rs`) | 4.39.0 apps can hold the bare id from before the client id `antigravity/gemini-4-neon`; responses report only the client id | No supported app or rollback is 4.39.0 |
| `POST /uploads?name=` stores one whole body as a single attempt at a fresh resumable upload, discarded unless stored | `legacy_upload` (`http/server/files.rs`) | Apps and browser bridges before resumable uploads attach files this way, and the gateway deploys before the iPhone, the Mac apps and TestFlight builds update | The iPhone, the iPad and both Mac apps run a build with resumable uploads, the deployed browser bridge proxies `/uploads/<id>`, and no supported rollback build predates either |

Accepted degradation while older native and web clients use a schema 5 gateway:
the gateway no longer emits `pinName`, so those clients do not see pins after
acknowledgment, and pinned chats can appear settled after three idle days.
Their Settle action still unpins the chat for every device.

## APNs broker rollout

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Omit `relevance_score` unless `/healthz` confirms support | `PushBroker.supports_live_activity_relevance` | Older AgenTTY brokers reject unknown request fields | Every supported broker and rollback accepts relevance scores |

## Gateway: wire fields and handlers kept for out-of-repository consumers

The app no longer reads any of these. the private operator configuration repository (the automation service and
`codex-threads`) and esmalib still do until they are checked against the new
gateway. Removal package X10.5, after the phase 10 deploy and acceptance, on
both hosts.

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Full Claude content fanout until a connection first sends `conversation/subscriptions/set` | `gateway/subscriptions.rs`, connection-owned `ContentSubscriptions` | Gateways deploy before apps; older TestFlight builds, `rc-gateway`, `codex-threads`, automations, agent-calls and launcher callbacks still observe Claude without a subscription set | Every shipped app and gateway client sends the set, including an explicit empty set when observing no thread |
| `latestSequence`, `oldestSequence`, `gapBefore` in `daemon/replayNotifications` results | `ReplayPage` (`notifications/history.rs`) | Consumers that predate `hasMore`, `throughSequence` and `epoch` page on them | X10.5: the live automation and `esmalib notify send` pass against the new gateway |
| `sinceUnixSeconds` request parameter | `NotificationHistory` (`notifications/history.rs`) | Previously deployed automation runtimes use it; new recovery uses `turn/inspect` | Both gateways and the automation service have accepted the new recovery path; remove in the next gateway cleanup |
| `appServerInventoryAvailable` beside `coverage` in `daemon/activeTurns` and its change notification | `ActivityContent` (`gateway/activity.rs`) | It mirrors `coverage.codex` for `codex-threads` and older clients | X10.5, after `rc_gateway.py steer` and `codex-threads` read `coverage` |
| `calls/device/register` and `calls/device/unregister` | `Gateway` calls handlers (`gateway/calls.rs`), dispatch table (`rpc/dispatch.rs`) | Builds that register a VoIP device per call store | X10.5 |
| `navigation/device/register` | `gateway/rpc_methods.rs`, `NavigationDestination` (`navigation.rs`) | Builds that register the navigation device outside the registry | X10.5 |
| `calls/host` | `gateway/calls.rs`, `rpc/dispatch.rs` | `agent-calls/agent_calls/cli.py` still resolves the call host through it | `agent-calls` stops calling it (X10.5 or earlier, whichever removes the CLI use) |
| Legacy token-file fallback while `devices.json` was never written: `apns_device_token`, `active_tasks_live_activity_token`, `apns_environment`, `apns_notification_identity.json`, `agent-calls.json` `device`, `navigation-device.json` | `devices::legacy::Sources`, `DeviceRegistry`, `Origin::Legacy` (`devices/`) | Push and call delivery before the phone's first `devices/register` | X10.5, together with the two handlers above that still write those files |

## Gateway: native caller capture

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Darwin `agent/context/capture` accepts `{pid, startedAtUnixMicros}` alongside tagged `birth` | `CaptureParams` (`wire/agent_jobs.rs`) | Terminal Claude native-parent holders started before tagged birth reconnect with their original executable after a gateway upgrade | Keep through the first tagged-birth release; remove in the following release once all retained native-parent holders on both Macs have restarted with the tagged-birth client. Linux never accepts the Darwin shape. Ship the tagged client and gateway together: an older gateway rejects the new tagged client during a swap or after a gateway-only rollback, so rollback must restore the paired client too |

## Gateway: durable state and files from earlier builds

Each removal needs a read-only check on both hosts first; a host restored from
an old backup keeps its item until the check passes.

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Conversation marks schema 5 import | `conversation_marks/migration.rs`, `PRIOR_FILE_NAMES` in `conversation_marks.rs`, `OWNERS` in `runtime/install/claude_state.rs` | Gateway schema 6 adds `muted` with `mute` and `unmute` in `conversation-marks.v6.json`; previous gateways reject the unknown field and schema, so the v5 file stays untouched for rollback. A rolled-back gateway therefore does not see marks written after the upgrade, including an account adoption's merged marks, and its own edits stay hidden after re-upgrade while the v6 file exists. Clients offer muting only from schema 6 and drop pending mute changes against an older gateway. App builds before muting cannot decode a replica holding a pending mute change; after a downgrade that replica is set aside and the gateway's marks reload | Every host and account marks context holds v6 and no supported rollback gateway or app predates muting |
| Conversation marks schema 4 import and pending rename drain | `conversation_marks/migration.rs`, marks store and control-owned rename drain, `OWNERS` in `runtime/install/claude_state.rs` | Schema 5 separates a per-host pin flag from the thread name. Import carries legacy names through a durable queue, skipping a name equal to the current name or, for an untitled thread, a name found in its raw preview or existing prompt summary after trimming whitespace and a trailing ellipsis. This can discard a typed name that happens to occur there; an automatic title can then replace it. A pin from app 4.10.1 or later against a pre-v5 gateway can instead keep a preview-like name if its untitled thread begins with an escaped legacy JSON paste whose decoded text matches neither; Regenerate Name replaces it. The v4 and earlier files stay untouched for rollback | Every marks context holds v5, all pending renames have drained, and no supported rollback gateway requires v4 or earlier |
| `live-activity.json` left beside `live-activity-fleet.json` | `push::live_activity::load` | A rollback gateway restores its per-host rows from the older file; the fleet cache is best effort and never imports it | No supported rollback gateway predates the fleet cache; then delete the old file |
| `devices.json` version 2 with fleet tokens | `DeviceStore::required_version` (`devices/model.rs`) | A store stays version 1 until a fleet token is registered, so rollback keeps working until then; an older binary refuses push and registry operations on version 2 while staying healthy | Forward-only: no supported rollback gateway predates version 2 |
| Conversation marks schema 3 import | `conversation_marks/migration.rs`, `PRIOR_FILE_NAMES` in `conversation_marks.rs`, `OWNERS` in `runtime/install/claude_state.rs` | Gateway schema 4 adds `changesView` and `setChangesView` in `conversation-marks.v4.json`; previous gateways reject the unknown field and schema, so the v3 file stays untouched for rollback. App builds before changes views cannot decode a replica holding a pending `setChangesView`; after a downgrade that replica is set aside and the gateway's marks reload | Every host and account marks context holds v4 and no supported rollback gateway or app predates changes views |
| Conversation marks schema 2 import | `conversation_marks/migration.rs`, `ConversationMarksStore` | Gateway schema 3 adds `doneThrough` in `conversation-marks.v3.json`; previous gateways reject unknown fields and exact schema mismatches, so v2 and v1 files stay untouched for rollback | Every host and account marks context holds v3 and no supported rollback gateway predates done suggestions |
| Conversation marks schema 1 import, its read of `conversation-handoffs.json`, and the `pendingNativeUnarchive` drain | `conversation_marks/migration.rs`, `ConversationMarksStore::pending_native_unarchives` and `complete_native_unarchives`, `Gateway::drain_pending_native_unarchives` (`gateway/rpc_methods.rs`) | Settlement replaced Archive. Hosts hold `conversation-marks.json` with `archivedAt`, left untouched so a rollback to an older gateway reads valid marks, and purpose-free natively archived Codex threads must reappear in `thread/list` | A release after the one that introduced settlement has run on both hosts, every marks context there has `conversation-marks.v3.json`, and none still lists `pendingNativeUnarchive` |
| Restart journal `schemaVersion` 1 migration | `migrate` in `providers/claude/restart.rs` | The migration lacks deployed-build provenance, and journals written by earlier gateways may still exist | No journal on either host has `schemaVersion` 1 |
| Retired Codex and Claude enrollment IDs | Provider adoption receipts and one account redirect | Old app windows, archived automation receipts, reply routes and launcher resume paths still name retired enrollments; `/ws` accepts any generation and serves the default | No served redirect for 14 days and old app windows, receipts, callbacks and launcher paths migrated or retired; remove both `retiredClaudeAccountIds` and `retiredCodexAccountIds` with the redirect, then explicitly retire cold source homes; see [Provider accounts](provider-accounts.md#codex-enrollment-adoption) |
| Scoped pending pre-retirement mark-all reads | `ConversationMarksStore::update`, immutable `readScopes` in the Codex adoption receipt | Old app state can hold an unsent mark-all edit for the original default or a retired account, including uncached conversations; the merged global baseline cannot express that scope | Every supported device has durably converted and acknowledged all pre-retirement pending marks and no supported rollback app can create them. Keep the scope evidence after cold profiles are removed; missing old evidence must fail visibly, never infer from current history |
| Forward-only Codex adoption commit | `runtime::retire_codex_accounts`, registry pending commit and installer profile snapshot | A previous gateway must not resume adopted work from both its cold enrollment home and the default | Before the pending registry removal commits, restore snapshots. After commit, binary rollback keeps adopted native/gateway state, empty enrollment registry and default recovery journal. Old app enrollment windows may fail on that binary. Remove the adoption adapter after both hosts are committed and supported rollback versions no longer understand enrollments |
| Pid record key `linuxProcessIdentity` | `PidRecord` (`providers/codex/daemon.rs`) | The Codex daemon (upstream `app-server-daemon`) still accepts and may have written it | The pinned fork stops accepting the alias and no running daemon was started before that build |
| Codex packages under `packages/standalone` for homes that already use them | `providers/codex/package.rs` | An existing home keeps its namespace instead of moving | No enrolled home uses `packages/standalone` |
| Removal of the old `launch-chatgpt-with-shared-codex` launcher on install and uninstall | `LEGACY_DESKTOP_LAUNCHER` (`runtime/install/transaction.rs`, `runtime/install/uninstall.rs`) | Hosts installed before the current launcher name | No enrolled host has the file |
| Approved packages before Codex 0.166 without `execServer` and its digest | Package manifest/approval readers and runtime source identity | Exact source capture and a source-approved reverse deployment must still read the previous package; new package approvals require the helper and its digest | No supported source or rollback package predates 0.166 |
| Official ChatGPT bundled Codex at `Contents/Resources/codex` or `Contents/Resources/codex-cli/bin/codex`, requiring exactly one present path | `read_bundled_codex_version` (`runtime/desktop.rs`), `chatgpt_matches_release` (`scripts/install-shared-codex-stack.zsh`) | The source official app uses the earlier layout and must remain usable during matched-stack rollback | Both hosts and every supported official-app rollback artifact use the newer layout |
| Claude minted-session record in its own `.minted` file | `providers/claude/conversation_index.rs` | Older gateways reject unknown records in the identity index, so a rollback must still read it | Rollback to a gateway before the record is no longer supported |
| Synthetic turn id `claude-turn-<n>` for history rows without an index identity | `providers/claude/projection.rs` | Sessions recorded before the identity index | No indexed session lacks row identities, or those sessions are re-indexed |
| Transcript reader accepts `parent_tool_use_id` as well as `parentToolUseID` | `activity/external/claude.rs` | Claude CLI versions write either spelling | The supported CLI range writes one |
| Claude native-subagent stores `<claude home>/remotecoder-agents/*.json` and their `.lock` files | None: nothing reads them; the install backup (`runtime/install/claude_state.rs`) and the applied profile migration (`accounts/claude_migration.rs`) still copy them | Gateways before 4.7.0 projected Claude Task subagents from them, so a rollback gateway still reads them | No supported rollback gateway predates 4.7.0; then delete the directory on each host |
| Gemini dedicated-profile import into `~/.gemini/antigravity-cli` | `migrate` in `providers/antigravity/migration.rs` | Gateways before 4.42.0 kept Gemini sessions under `<state>/antigravity/gemini`; the copy ends with the `native-profile-migrated` receipt | Every host with the provider holds `native-profile-migrated` or has no `<state>/antigravity/gemini` |
| Gemini shared-store split into per-thread stores | `split_thread_stores` in `providers/antigravity/migration.rs` | Earlier gateways kept every thread's native session in `~/.gemini/antigravity-cli`, where sibling `agy` workers resumed each other's conversations; the copy ends with the `thread-stores-migrated` receipt, and the shared copies stay for rollback and transcript links | Every host with the provider holds `thread-stores-migrated` and no supported rollback gateway predates per-thread stores |
| Gemini turn kind | `TurnRecord` in `providers/antigravity/store.rs` | User turns omit `kind`; explicit compaction stores `"kind":"compaction"`. Older readers ignore the field, and current readers default older records to user turns | Keep the missing-field default while pre-compaction records remain readable |

## Tools and other repositories

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Legacy replay probe of `latestSequence` | `dev-tools/src/remotecoder_tools/performance.py` | Proves the gateway still serves the old cursor | X10.5 removes the fields it checks |
| esmalib and the private operator configuration repository fallbacks to the legacy token files and old replay fields | esmalib reader, `automation_service`, `codex-threads` (other repositories) | They must work against a gateway on either side of the deploy | X10.5, each in a focused commit in its own repository |
| Restoring pre-renumbering thread-history migration versions | `scripts/codex-thread-history-legacy-versions.py` | The Codex fork moved its private thread-history migrations out of upstream's version range, and the candidate rewrites that bookkeeping on first open. Runtimes built before the move (0.155.0-alpha.16, 0.158.0-alpha.2.1) cannot open a rewritten database, so a reverse deployment onto one of them needs the old bookkeeping back | Both hosts have accepted a runtime with the renumbered migrations and no retained rollback asset predates it |

| Legacy compilation eviction activation | `scripts/build_cache.py.load_policy`, configs `build/compilation-cache-policy.json` and `build/compilation-cache-eviction.json` | The legacy policy flag stays false while the new activation file enables only the corrected owner; stale worktrees must not delete outside RemoteCoder-Build | No supported release or live worktree uses the old activation flag or its broader eviction implementation |
| Legacy six-key `build/macos-cache-policy.json` reader | Pinned older `scripts/build_cache.py` in immutable release tags and live worktrees; source in the private maintainer build policy | Re-running supported releases and older worktrees must keep reading their exact policy schema. New runners use `compilation-cache-policy.json` for retention and `compilation-cache-eviction.json` for activation | No supported release tag or live worktree predating the aggregate compilation policy still loads this file |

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

## Release cache

| Path | Owner | Reason | Removal condition |
|---|---|---|---|
| Mac App Store package as completion marker through 3.73.0 | `scripts/release-cache.py`, `mac_completion` | Retained direct releases predate the independent direct completion marker | Neither host retains a release reference at 3.73.0 or earlier; then use the direct marker for every retained release |
| `testflight-` symbol directory names through 3.73.0 | `scripts/release-cache.py`, `symbol_directory` | Retained pre-migration direct dSYMs use the former TestFlight label | Neither host retains a release reference at 3.73.0 or earlier; then use `direct-` for every retained symbol directory |

The gateway projects the current parent tag into the legacy thread header
`parentThreadId` for app versions that do not read `parent`. The value is the
parent's thread ID only when the parent belongs to this host; remote parents
and promoted roots project to null. The authoritative header field is
`parent: {hostId, threadId} | null`. Remove the flat projection when the minimum
supported app version reads the nested parent address.

## Codex 0.166 attached-thread metadata

Migration 0062 adds nullable `threads.attached_thread_parent_id` and its partial
index. The retained 0.163 runtime ignores newer migrations and continues reading
the same tables. Threads attached while running 0.163 retain a NULL parent when
upgraded again; their turns and transcript remain readable. Native copied-home
acceptance owns the source → candidate → source proof.

The managed app-server injects `passthrough_image_store`, whose inline attachment
store always returns image bytes. Generated-image history therefore retains
`result`, including when 0.166 adds `generationId` and `inputImages`. The retained
0.163 runtime and current Swift clients require that inline field. Changing the
injected store to produce `fileId` requires client support and a new rollback
boundary before enabling that writer.

The retired-profile adoption reader admits the exact reviewed state-61 schema
and migration pair alongside current state-62. Its named-column copy into a
state-62 host gives older rows a NULL attached parent. Every import attempt,
including a saved-plan retry, rechecks target columns before copying source
files. A state-62 source cannot import into a state-61 host: it fails before
writes and requires the owning native runtime to upgrade the target first.
Native package approval checks only the named current schema pair.

### Inline HTML visual history

- `remotecoder_visual_reply_v1` reads as ordinary message text in native and
  web history. Remove once retained history and active Codex declarations no
  longer contain or advertise the marker.
- Publications without `rcVisual.marker` keep their original tool position.
  Drop automatic placement only after history contains no such publications.
- `window.remotecoder.sent` returns constant null. Remove once retained pages
  and active Codex tool declarations no longer refer to it.
