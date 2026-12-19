#if DEBUG
import SwiftUI

struct TurnEditsScenarioTurn {
    let request: String
    let thoughtSeconds: Int
    let reply: String
    let changes: [CodexAppServerV2.FileUpdateChange]

    var edits: ReplyEdits {
        guard let edits = PreviewFixtures.replyEdits([changes]) else {
            preconditionFailure("Turn edits scenario has no edits")
        }
        return edits
    }
}

enum TurnEditsScenario {
    static let large = TurnEditsScenarioTurn(
        request: "Drafts get lost when the phone goes offline mid-send. Make them survive offline and sync when the connection comes back, on iPhone, Mac and web.",
        thoughtSeconds: 192,
        reply: """
        Drafts now save locally on every keystroke and sync through the gateway when the connection returns. \
        If two devices edited the same draft, the newer edit wins and the older one stays recoverable.

        - `DraftStore` owns local persistence; `DraftSyncQueue` sends pending drafts on reconnect.
        - The gateway gains `drafts/sync` with revision checks, and the web client uses the same rule.
        - The old defaults-based draft cache is gone. Tests cover relaunch, ordering and conflicts on all three sides.
        """,
        changes: [
        PreviewFixtures.edit("Core/Sources/RemoteCoderCore/Drafts/DraftStore.swift", #"""
        import Foundation

        actor DraftStore {
            private var drafts: [ConversationAddress: Draft] = [:]
            private let directory: URL

            init(directory: URL) {
                self.directory = directory
            }

            func save(_ draft: Draft) throws {
                drafts[draft.address] = draft
                let data = try JSONEncoder().encode(draft)
                try data.write(to: file(for: draft.address), options: .atomic)
            }

            func draft(for address: ConversationAddress) -> Draft? {
                drafts[address]
            }

            func pending() -> [Draft] {
                drafts.values.filter { !$0.synced }.sorted { $0.revision < $1.revision }
            }

            private func file(for address: ConversationAddress) -> URL {
                directory.appending(path: "\(address.hostID)-\(address.threadID).json")
            }
        }
        """#, kind: .add),
        PreviewFixtures.edit("Core/Sources/RemoteCoderCore/Drafts/DraftSyncQueue.swift", #"""
        import Foundation

        actor DraftSyncQueue {
            private let store: DraftStore
            private let client: GatewayClient
            private var running: Task<Void, Never>?

            init(store: DraftStore, client: GatewayClient) {
                self.store = store
                self.client = client
            }

            func connectionRestored() {
                guard running == nil else { return }
                running = Task { await drain() }
            }

            private func drain() async {
                defer { running = nil }
                for draft in await store.pending() {
                    guard let accepted = try? await client.syncDraft(draft) else { return }
                    try? await store.save(accepted)
                }
            }
        }
        """#, kind: .add),
        PreviewFixtures.edit("Core/Sources/RemoteCoderCore/Drafts/DraftConflict.swift", #"""
        struct DraftConflict: Equatable {
            let local: Draft
            let remote: Draft

            var newer: Draft { local.editedAt >= remote.editedAt ? local : remote }
            var older: Draft { newer == local ? remote : local }
        }
        """#, kind: .add),
        PreviewFixtures.edit("Core/Sources/RemoteCoderCore/Gateway/GatewayClient.swift", #"""
        @@ -212,6 +212,15 @@ actor GatewayClient {
                 return try decode(ThreadReadResponse.self, from: response)
             }

        +    func syncDraft(_ draft: Draft) async throws -> Draft {
        +        let response = try await call("drafts/sync", params: DraftSyncParams(draft: draft))
        +        let result = try decode(DraftSyncResult.self, from: response)
        +        switch result {
        +        case .accepted(let stored): return stored
        +        case .conflict(let remote): return DraftConflict(local: draft, remote: remote).newer
        +        }
        +    }
        +
        """#),
        PreviewFixtures.edit("Core/Sources/RemoteCoderCore/Gateway/GatewayMethods.swift", #"""
        @@ -41,7 +41,9 @@ enum GatewayMethod: String {
             case threadRead = "thread/read"
        -    case draftSave = "draft/save"
        +    case draftSync = "drafts/sync"
        +    case draftList = "drafts/list"
        +    case draftDelete = "drafts/delete"
        """#),
        PreviewFixtures.edit("Core/Tests/RemoteCoderCoreTests/Drafts/DraftStoreTests.swift", #"""
        import Testing
        @testable import RemoteCoderCore

        @Test func savedDraftSurvivesRelaunch() async throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            let draft = Draft.fixture(text: "Make drafts survive offline")
            try await DraftStore(directory: directory).save(draft)
            let reopened = DraftStore(directory: directory)
            #expect(await reopened.draft(for: draft.address) == draft)
        }

        @Test func pendingDraftsKeepRevisionOrder() async throws {
            let store = DraftStore(directory: URL.temporaryDirectory)
            try await store.save(.fixture(revision: 2))
            try await store.save(.fixture(revision: 1))
            #expect(await store.pending().map(\.revision) == [1, 2])
        }
        """#, kind: .add),
        PreviewFixtures.edit("Core/Tests/RemoteCoderCoreTests/Drafts/DraftConflictTests.swift", #"""
        import Testing
        @testable import RemoteCoderCore

        @Test func newerEditWins() {
            let local = Draft.fixture(editedAt: .now)
            let remote = Draft.fixture(editedAt: .now.addingTimeInterval(-60))
            #expect(DraftConflict(local: local, remote: remote).newer == local)
        }
        """#, kind: .add),
        PreviewFixtures.edit("RemoteCoder/UI/Chat/Composer/ChatComposerView.swift", #"""
        @@ -318,9 +318,12 @@ struct ChatComposerView: View {
                     .onChange(of: screen.input) { _, text in
        -                screen.draftCache.store(text)
        -                screen.draftCache.flushIfIdle()
        +                Task { await screen.drafts.save(text) }
        +            }
        +            .overlay(alignment: .topTrailing) {
        +                DraftSyncBadge(state: screen.draftSyncState)
        """#),
        PreviewFixtures.edit("RemoteCoder/UI/Chat/Composer/ComposerDocument.swift", #"""
        @@ -88,6 +88,10 @@ final class ComposerDocument {
             var text: String
        +    var revision = 0
        +    var editedAt = Date.distantPast
        +
        +    func touch() { revision += 1; editedAt = .now }
        """#),
        PreviewFixtures.edit("RemoteCoder/UI/Chat/Composer/DraftSyncBadge.swift", #"""
        import SwiftUI

        struct DraftSyncBadge: View {
            let state: DraftSyncState

            var body: some View {
                if state == .waiting {
                    Image(systemName: "icloud.slash")
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Saved on this device")
                }
            }
        }
        """#, kind: .add),
        PreviewFixtures.edit("RemoteCoder/UI/Chat/Composer/LegacyDraftCache.swift", #"""
        final class LegacyDraftCache {
            private var pending: String?
            private let defaults: UserDefaults

            init(defaults: UserDefaults) { self.defaults = defaults }

            func store(_ text: String) { pending = text }

            func flushIfIdle() {
                guard let pending else { return }
                defaults.set(pending, forKey: "composer.draft")
                self.pending = nil
            }
        }
        """#, kind: .delete),
        PreviewFixtures.edit("RemoteCoder/Chat/ChatScreenModel.swift", #"""
        @@ -140,8 +140,11 @@ final class ChatScreenModel {
             let target: ChatTargetModel
        -    let draftCache: LegacyDraftCache
        +    let drafts: DraftStore
        +    private(set) var draftSyncState = DraftSyncState.synced
        +
        +    func connectionChanged(online: Bool) { draftSyncState = online ? .syncing : .waiting }
        """#),
        PreviewFixtures.edit("host-daemon-rs/src/drafts/mod.rs", #"""
        mod sync;

        pub use sync::{sync_draft, DraftSyncResult};

        #[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
        pub struct Draft {
            pub thread_id: String,
            pub text: String,
            pub revision: u64,
            pub edited_at_ms: u64,
        }
        """#, kind: .add),
        PreviewFixtures.edit("host-daemon-rs/src/drafts/sync.rs", #"""
        use super::Draft;

        pub enum DraftSyncResult {
            Accepted(Draft),
            Conflict(Draft),
        }

        pub fn sync_draft(stored: Option<&Draft>, incoming: Draft) -> DraftSyncResult {
            match stored {
                Some(current) if current.revision > incoming.revision => DraftSyncResult::Conflict(current.clone()),
                _ => DraftSyncResult::Accepted(incoming),
            }
        }
        """#, kind: .add),
        PreviewFixtures.edit("host-daemon-rs/src/rpc/methods.rs", #"""
        @@ -77,6 +77,8 @@ pub fn route(method: &str) -> Option<Handler> {
                 "thread/read" => Some(thread_read),
        +        "drafts/sync" => Some(drafts_sync),
        +        "drafts/list" => Some(drafts_list),
        """#),
        PreviewFixtures.edit("host-daemon-rs/tests/drafts_sync.rs", #"""
        use remote_coder_gateway::drafts::{sync_draft, Draft, DraftSyncResult};

        #[test]
        fn older_revision_reports_conflict() {
            let stored = Draft { thread_id: "t".into(), text: "new".into(), revision: 3, edited_at_ms: 20 };
            let incoming = Draft { revision: 2, ..stored.clone() };
            assert!(matches!(sync_draft(Some(&stored), incoming), DraftSyncResult::Conflict(_)));
        }
        """#, kind: .add),
        PreviewFixtures.edit("web-client/src/drafts/draftStore.ts", #"""
        import { openDB } from "idb";

        export async function saveDraft(draft: Draft): Promise<void> {
          const db = await openDB("remotecoder-drafts", 1, {
            upgrade: (database) => database.createObjectStore("drafts", { keyPath: "threadId" }),
          });
          await db.put("drafts", { ...draft, synced: false });
        }

        export async function pendingDrafts(): Promise<Draft[]> {
          const db = await openDB("remotecoder-drafts", 1);
          return (await db.getAll("drafts")).filter((draft) => !draft.synced);
        }
        """#, kind: .add),
        PreviewFixtures.edit("web-client/src/composer/Composer.tsx", #"""
        @@ -54,7 +54,9 @@ export function Composer({ thread }: ComposerProps) {
           const [text, setText] = useState(thread.draft ?? "");
        -  useEffect(() => localStorage.setItem(thread.id, text), [text]);
        +  useEffect(() => {
        +    void saveDraft({ threadId: thread.id, text, revision: Date.now() });
        +  }, [thread.id, text]);
        """#),
        PreviewFixtures.edit("web-client/src/drafts/draftStore.test.ts", #"""
        import { expect, test } from "vitest";
        import { pendingDrafts, saveDraft } from "./draftStore";

        test("unsynced drafts are pending", async () => {
          await saveDraft({ threadId: "t1", text: "offline", revision: 1 });
          expect((await pendingDrafts()).map((draft) => draft.threadId)).toEqual(["t1"]);
        });
        """#, kind: .add),
        PreviewFixtures.edit("docs/system-architecture.md", #"""
        @@ -403,6 +403,10 @@ ## Composer drafts
         Drafts belong to the conversation address, not the device.
        -The composer caches unsent text in user defaults until the app idles.
        +Every keystroke saves the draft locally through `DraftStore`. When the
        +connection returns, `DraftSyncQueue` sends pending drafts through
        +`drafts/sync`; on a revision conflict the newer edit wins and the older
        +one stays recoverable.
        """#),
        ]
    )

    static let small = TurnEditsScenarioTurn(
        request: "The composer feels a little tall when it's folded. Tighten it a bit.",
        thoughtSeconds: 38,
        reply: "The folded composer is now 4 pt shorter with slightly narrower side padding; the expanded layout is unchanged.",
        changes: [
        PreviewFixtures.edit("RemoteCoder/UI/Chat/Composer/ChatComposerView.swift", #"""
        @@ -402,7 +402,7 @@ struct ChatComposerView: View {
                 HStack(spacing: 8) {
        -            .padding(.horizontal, 14)
        +            .padding(.horizontal, 12)
        """#),
        PreviewFixtures.edit("RemoteCoder/UI/Chat/Composer/ComposerMetrics.swift", #"""
        @@ -12,6 +12,7 @@ enum ComposerMetrics {
             static let cornerRadius: CGFloat = 26
        -    static let minimumHeight: CGFloat = 44
        +    static let minimumHeight: CGFloat = 40
        +    static let foldedHeight: CGFloat = 36
        """#),
        ]
    )
}

struct TurnEditsScenarioView<Edits: View>: View {
    let turn: TurnEditsScenarioTurn
    let edits: Edits

    init(_ turn: TurnEditsScenarioTurn, @ViewBuilder edits: () -> Edits) {
        self.turn = turn
        self.edits = edits()
    }

    var body: some View {
        PreviewMessage(user: turn.request)
        PreviewThought(seconds: turn.thoughtSeconds)
        PreviewMessage(reply: turn.reply)
        edits
    }
}

#Preview("Scenario · large turn") {
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.large) { ReplyEditsView(edits: TurnEditsScenario.large.edits) }
    }
}

#Preview("Scenario · small turn") {
    ChatScreenPreview(pills: .none) {
        TurnEditsScenarioView(TurnEditsScenario.small) { ReplyEditsView(edits: TurnEditsScenario.small.edits) }
    }
}
#endif
