import AVFAudio
import CryptoKit
@testable import DictationLibrary
import Foundation
import Testing
@testable import RemoteCoder

@MainActor
@Suite struct InstantDictationTests {
    private static let group = "group.synthetic.dictations"

    @Test func configurationSharesRecentDictationsOnlyFromAResolvedGroup() throws {
        let ios = try #require(DictationLibraryConfiguration(info: ["RemoteCoderCloudKitEnvironment": "Production", "DictationRecentAppGroup": Self.group]))
        guard case .publisher(let group, let environment)? = ios.recent else { Issue.record("expected a publisher"); return }
        #expect(group == Self.group)
        #expect(environment == "Production")
        #expect(ios.directoryName == "dictation-library")

        let development = try #require(DictationLibraryConfiguration(info: ["RemoteCoderCloudKitEnvironment": "Development", "DictationRecentAppGroup": Self.group]))
        guard case .publisher(_, "Development")? = development.recent else { Issue.record("expected a Development publisher"); return }
        #expect(development.directoryName == "dictation-library-development")

        #expect(try #require(DictationLibraryConfiguration(info: ["RemoteCoderCloudKitEnvironment": "Production"])).recent == nil)
        #expect(try #require(DictationLibraryConfiguration(info: ["RemoteCoderCloudKitEnvironment": "Production", "DictationRecentAppGroup": "$(RC_DICTATION_RECENT_APP_GROUP)"])).recent == nil)
        #expect(DictationLibraryConfiguration(info: ["DictationRecentAppGroup": Self.group]) == nil)
        #expect(DictationLibraryConfiguration(info: ["RemoteCoderCloudKitEnvironment": "Sandbox"]) == nil)
    }

    @Test func onlyMinePersistsTheSelectedChildBeforeItsUnfilteredParent() async throws {
        let plan = try await syntheticPlan()
        let capture = UUID()
        let single = SharedDictationLibrary.resultVersions(everyone: "Everyone", everyoneModel: "provider", filtered: nil,
                                                           recordingID: capture, plan: plan, createdAt: .now)
        #expect(single.map(\.delivery) == [.selected])
        #expect(single.first?.parentResultID == nil)
        #expect(single.first?.text == "Everyone")

        let pair = SharedDictationLibrary.resultVersions(everyone: "Everyone and another voice", everyoneModel: "provider",
            filtered: ("", "filter"), recordingID: capture, plan: plan, createdAt: .now)
        #expect(pair.map(\.delivery) == [.selected, .unfiltered])
        #expect(pair[0].createdAt > pair[1].createdAt)
        #expect(pair[0].text.isEmpty)
        #expect(pair[0].model == "filter")
        #expect(pair[0].parentResultID == pair[1].id)
        #expect(pair[1].parentResultID == nil)
        #expect(pair[1].text == "Everyone and another voice")
        #expect(Set(pair.map(\.captureID)) == [capture])
    }

    @Test(.timeLimit(.minutes(1))) func selectedTextReachesTheGroupBeforeSealingAndSwitchingSharingOffPurgesIt() async throws {
        let root = URL.temporaryDirectory.appending(path: "SyntheticRecent.\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = DictationPublicationCloud()
        let container = root.appending(path: "group", directoryHint: .isDirectory)
        let publishing = DictationRecentSharing.publisher(groupIdentifier: Self.group, environment: "Development")
        let publisher = try DictationLibraryStore(directory: root.appending(path: "publisher"), source: "synthetic", capacityBytes: 16 * 1_024 * 1_024,
                                                  cloud: cloud, recent: publishing, recentGroupContainer: container)
        let reader = try DictationLibraryStore(directory: root.appending(path: "reader"), source: "reader", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud,
                                               recent: .reader(groupIdentifier: Self.group, environment: "Development"), recentGroupContainer: container)
        let library = SharedDictationLibrary(directory: root.appending(path: "publisher"), background: DictationFixtureBackground(),
                                             recent: publishing, openStore: { _ in publisher })
        defer { library.cancelPublication() }
        await library.publish()
        _ = try await reader.refresh()
        let session = try #require(await reader.confirmedSession())

        let capture = try #require(try await library.prepare(configuration: .init(model: .elevenLabsScribeV2, language: .english)))
        let writer = try #require(capture.writer)
        try appendSyntheticAudio(to: writer)
        let versions = SharedDictationLibrary.resultVersions(everyone: "Mine and theirs", everyoneModel: "provider",
            filtered: ("Mine", "filter"), recordingID: capture.id, plan: capture.plan, createdAt: .now)
        library.archive(versions)
        await library.finishArchiving()

        let textFirst = try await waitForRecent(reader, session: session) { $0.contains { $0.captureID == capture.id && $0.result != nil } }
        let early = try #require(textFirst.first { $0.captureID == capture.id })
        #expect(early.result?.id == versions[0].id)
        #expect(early.result?.text == "Mine")
        #expect(early.result?.parentResultID == versions[1].id)
        #expect(early.audio == nil)
        #expect(!textFirst.contains { $0.result?.id == versions[1].id })

        library.finish(capture)
        await library.finishArchiving()
        let sealed = try await waitForRecent(reader, session: session) { $0.contains { $0.captureID == capture.id && $0.audio != nil } }
        let audio = try #require(sealed.first { $0.captureID == capture.id }?.audio)
        #expect(sealed.first { $0.captureID == capture.id }?.result?.id == versions[0].id)
        let copy = root.appending(path: "copy.caf")
        #expect(try await reader.copyRecentOriginal(for: capture.id, to: copy, session: session))
        let bytes = try Data(contentsOf: copy)
        #expect(Int64(bytes.count) == audio.byteCount)
        #expect(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == audio.sha256.lowercased())

        library.setArchiveEnabled(false)
        for await saving in Observations({ @MainActor in library.isSavingSettings }) where !saving { break }
        _ = try await waitForRecent(reader, session: session) { !$0.contains { $0.captureID == capture.id } }
    }

    @Test(.timeLimit(.minutes(1))) func syntheticProbeRecordsTextBeforeTheVerifiedOriginal() async throws {
        let root = URL.temporaryDirectory.appending(path: "SyntheticProbe.\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try syntheticLibraryStore(at: root, cloud: DictationPublicationCloud())
        let library = SharedDictationLibrary(directory: root, background: DictationFixtureBackground(), openStore: { _ in store })
        defer { library.cancelPublication() }
        let request = try #require(SyntheticDictationProbe.Request(arguments: [
            SyntheticDictationProbe.launchArgument, "-dictation-synthetic-text", "Synthetic probe text", "-dictation-synthetic-only-mine",
        ]))
        var recorded: [SyntheticDictationProbe.Receipt] = []
        let receipt = await SyntheticDictationProbe.run(request, library: library) { recorded.append($0) }

        #expect(recorded.map(\.status) == [.resultSaved, .sealed, .published])
        #expect(recorded.first?.original == nil)
        #expect(receipt.results.map(\.delivery) == ["selected", "unfiltered"])
        #expect(receipt.results.first?.text == "Synthetic probe text")
        #expect(receipt.results.first?.parentResultID == receipt.results.last?.id)
        let original = try #require(receipt.original)
        #expect(original.fileMatches)
        #expect(original.byteCount > 0)
        let entry = try #require(try await store.entries().first { $0.capture.id == receipt.captureID })
        #expect(Set(entry.results.map(\.id)) == Set(receipt.results.map(\.id)))
        #expect(entry.published)
    }

    @Test func syntheticProbeRunsOnlyInASignedDevelopmentBuild() throws {
        let development: [String: Any] = ["RemoteCoderCloudKitEnvironment": "Development", "DictationRecentAppGroup": Self.group]
        let signed: [String: Any] = ["com.apple.developer.icloud-container-environment": "Development"]
        #expect(throws: SyntheticDictationProbe.Refusal.notDevelopment) {
            try SyntheticDictationProbe.admit(info: ["RemoteCoderCloudKitEnvironment": "Production", "DictationRecentAppGroup": Self.group], signed: signed)
        }
        #expect(throws: SyntheticDictationProbe.Refusal.signedEnvironmentDiffers) { try SyntheticDictationProbe.admit(info: development, signed: nil) }
        #expect(throws: SyntheticDictationProbe.Refusal.signedEnvironmentDiffers) {
            try SyntheticDictationProbe.admit(info: development, signed: ["com.apple.developer.icloud-container-environment": "Production"])
        }
        #expect(throws: SyntheticDictationProbe.Refusal.recentGroupMissing) {
            try SyntheticDictationProbe.admit(info: ["RemoteCoderCloudKitEnvironment": "Development"], signed: signed)
        }
        let admitted = try SyntheticDictationProbe.admit(info: development, signed: signed)
        #expect(admitted.directoryName == "dictation-library-development")
        #expect(SyntheticDictationProbe.Request(arguments: ["-dictation-synthetic-text", "ignored"]) == nil)
    }

    @Test func signedEntitlementsAreReadFromTheCodeSignature() throws {
        let entitlements = try PropertyListSerialization.data(fromPropertyList: ["com.apple.developer.icloud-container-environment": "Development"],
                                                              format: .xml, options: 0)
        var binary = Data()
        func little(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { binary.append(contentsOf: $0) } }
        func big(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { binary.append(contentsOf: $0) } }
        for value: UInt32 in [0xFEED_FACF, 0x0100_000C, 0, 2, 1, 16, 0, 0] { little(value) }
        for value: UInt32 in [0x1D, 16, 48, UInt32(28 + entitlements.count)] { little(value) }
        for value: UInt32 in [0xFADE_0CC0, UInt32(28 + entitlements.count), 1, 5, 20] { big(value) }
        for value: UInt32 in [0xFADE_7171, UInt32(8 + entitlements.count)] { big(value) }
        binary.append(entitlements)
        let parsed = try #require(SignedEntitlements.parse(binary))
        #expect(parsed["com.apple.developer.icloud-container-environment"] as? String == "Development")

        var unsigned = binary
        unsigned.replaceSubrange(32..<36, with: [0x19, 0, 0, 0])
        #expect(SignedEntitlements.parse(unsigned) == nil)
        #expect(SignedEntitlements.parse(Data(binary.prefix(40))) == nil)
    }

    private func syntheticPlan() async throws -> DictationPlan {
        let root = URL.temporaryDirectory.appending(path: "SyntheticPlan.\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try syntheticLibraryStore(at: root, cloud: DictationPublicationCloud())
        let library = SharedDictationLibrary(directory: root, background: DictationFixtureBackground(), openStore: { _ in store })
        defer { library.cancelPublication() }
        await library.publish()
        return try #require(try await library.prepare(configuration: .init(model: .elevenLabsScribeV2, language: .english))).plan
    }

    private func waitForRecent(_ reader: DictationLibraryStore, session: DictationAccountSession,
                               until condition: ([RecentDictation]) -> Bool) async throws -> [RecentDictation] {
        for await _ in await reader.recentEvents() {
            let recent = try await reader.recentDictations(session: session)
            if condition(recent) { return recent }
        }
        throw CancellationError()
    }

    private func appendSyntheticAudio(to writer: DictationCaptureWriter) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        audio.frameLength = 4_800
        let samples = try #require(audio.floatChannelData?[0])
        for index in 0..<4_800 { samples[index] = Float(sin(Double(index) * 0.1)) * 0.2 }
        try writer.configure(format: format)
        writer.append(audio)
    }
}
