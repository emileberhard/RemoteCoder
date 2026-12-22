import AVFAudio
import CloudKit
@testable import DictationLibrary
import Foundation
import Testing
@testable import RemoteCoder

@MainActor
final class DictationFixtureBackground: BackgroundExecution {
    private(set) var holds = 0
    private(set) var releases = 0
    private var expiration: (@MainActor () -> Void)?
    func hold(named name: String, onExpiration: @escaping @MainActor () -> Void) { holds += 1; expiration = onExpiration }
    func holdWithGrace(named name: String, for grace: Duration, onExpiration: @escaping @MainActor () -> Void) { hold(named: name, onExpiration: onExpiration) }
    func release() { releases += 1; expiration = nil }
    func expire() { expiration?() }
    func reset() { holds = 0; releases = 0 }
}

@MainActor
@Suite struct DictationPublicationTests {
    @Test func sealingAndResultsKeepOneBackgroundHoldAndDoNotRefreshTheProfile() async throws {
        let fixture = try await fixture()
        defer { fixture.cleanUp() }
        let capture = try #require(try await fixture.library.prepare(configuration: .init(model: .elevenLabsScribeV2, language: .english)))
        try appendAudio(to: capture)
        await fixture.cloud.holdNextCreate()
        fixture.library.finish(capture)
        await fixture.cloud.waitUntilHeld()
        _ = fixture.library.result(DictationTranscript(text: "Synthetic result", model: "synthetic"), recordingID: capture.id, plan: capture.plan)
        await fixture.library.finishArchiving()
        #expect(fixture.background.holds == 1)
        #expect(fixture.background.releases == 0)
        fixture.library.applicationDidEnterBackground()
        await fixture.cloud.release()
        await fixture.library.publish()
        #expect(fixture.background.releases == 1)
        #expect(await fixture.cloud.resultCount == 1)
        #expect(await fixture.cloud.profileReads == 1)
        #expect(try await fixture.store.status().pendingCaptureCount == 0)
    }

    @Test func expirationCancelsTheCurrentPassAndKeepsTheCapturePending() async throws {
        let fixture = try await fixture()
        defer { fixture.cleanUp() }
        let capture = try #require(try await fixture.library.prepare(configuration: .init(model: .elevenLabsScribeV2, language: .english)))
        try appendAudio(to: capture)
        await fixture.cloud.holdNextCreate()
        fixture.library.finish(capture)
        await fixture.cloud.waitUntilHeld()
        await fixture.library.finishArchiving()
        let started = AsyncStream<Void>.makeStream()
        let waiting = Task {
            started.continuation.yield(())
            started.continuation.finish()
            await fixture.library.publish()
        }
        for await _ in started.stream { break }
        fixture.background.expire()
        #expect(fixture.background.releases == 1)
        await fixture.cloud.release()
        await waiting.value
        let status = try await fixture.store.status()
        #expect(status.pendingCaptureCount == 1)
        #expect(status.failures.isEmpty)
        #expect(fixture.background.holds == 1)
        #expect(fixture.background.releases == 1)
    }

    @Test func expirationDuringSealingDoesNotStartAnotherPass() async throws {
        let gate = DictationSealingGate()
        let fixture = try await fixture { writer in
            await gate.wait()
            _ = try await writer.finish()
        }
        defer { fixture.cleanUp() }
        let capture = try #require(try await fixture.library.prepare(configuration: .init(model: .elevenLabsScribeV2, language: .english)))
        try appendAudio(to: capture)
        fixture.library.finish(capture)
        await gate.waitUntilStarted()
        fixture.background.expire()
        await gate.release()
        await fixture.library.finishArchiving()
        #expect(try await fixture.store.status().pendingCaptureCount == 1)
        #expect(await fixture.cloud.createCount == 0)
        #expect(fixture.background.holds == 1)
        #expect(fixture.background.releases == 1)
    }

    @Test func anEmptyDictationLeavesNothingPending() async throws {
        let fixture = try await fixture()
        defer { fixture.cleanUp() }
        let capture = try #require(try await fixture.library.prepare(configuration: .init(model: .elevenLabsScribeV2, language: .english)))
        fixture.library.finish(capture)
        await fixture.library.finishArchiving()
        #expect(try await fixture.store.status().pendingCaptureCount == 0)
        #expect(fixture.background.holds == 1)
        #expect(fixture.background.releases == 1)
    }

    @Test func voiceHistoryVerifiesTheAccountAtAColdLaunch() async throws {
        let root = URL.temporaryDirectory.appending(path: "SyntheticVoiceHistory.\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try syntheticLibraryStore(at: root, cloud: DictationPublicationCloud())
        let library = SharedDictationLibrary(directory: root, background: DictationFixtureBackground(), openStore: { _ in store })
        #expect(store.accountSession() == nil)
        let history = try #require(try await library.localVoiceHistory())
        #expect(history.recordings.isEmpty)
        try await history.validate()
    }

    @Test func anAbsentProfileArchivesNothingAndCreatesNoProfile() async throws {
        let root = URL.temporaryDirectory.appending(path: "SyntheticAbsentProfile.\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = DictationPublicationCloud(profile: nil)
        let store = try syntheticLibraryStore(at: root, cloud: cloud)
        let library = SharedDictationLibrary(directory: root, background: DictationFixtureBackground(), openStore: { _ in store })
        defer { library.cancelPublication() }
        await library.publish()
        #expect(await store.profileState() == .absent)

        #expect(try await library.prepare(configuration: .init(model: .elevenLabsScribeV2, language: .english)) == nil)
        await library.finishArchiving()
        await library.publish()

        let status = try await store.status()
        #expect(status.pendingCaptureCount == 0)
        #expect(status.heldCaptureCount == 0)
        #expect(try await store.entries().isEmpty)
        #expect(library.profile == nil)
        #expect(await cloud.profileSaves == 0)
        #expect(await cloud.createCount == 0)
    }

    @Test func aCachedProfileCapturesBeforeVerificationAsPendingWorkForThatAccount() async throws {
        let root = URL.temporaryDirectory.appending(path: "SyntheticCachedProfile.\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = DictationPublicationCloud()
        _ = try await syntheticLibraryStore(at: root, cloud: cloud).refresh()
        await cloud.setReachable(false)
        let store = try syntheticLibraryStore(at: root, cloud: cloud)
        let library = SharedDictationLibrary(directory: root, background: DictationFixtureBackground(), openStore: { _ in store })
        defer { library.cancelPublication() }

        let capture = try #require(try await library.prepare(configuration: .init(model: .azureMAITranscribe2, language: .english)))
        #expect(capture.account == nil)
        #expect(capture.plan.effectiveModel == DictationProfile.synthetic.preferredModel)
        try appendAudio(to: capture)
        library.finish(capture)
        _ = library.result(DictationTranscript(text: "Synthetic result", model: "synthetic"), recordingID: capture.id, plan: capture.plan)
        await library.finishArchiving()
        await library.publish()

        #expect(try await store.ownership(ofCapture: capture.id) == .awaitingVerification)
        let waiting = try await store.status()
        #expect(waiting.pendingCaptureCount == 1)
        #expect(waiting.heldCaptureCount == 0)
        let resolved = try #require(try await library.plan(for: capture.id))
        #expect(resolved.account == nil)
        #expect(resolved.plan == capture.plan)

        await cloud.setReachable(true)
        await library.publish()
        #expect(try await store.ownership(ofCapture: capture.id) == .current)
        #expect(try await store.status().pendingCaptureCount == 0)
        #expect(await cloud.resultCount == 1)
    }

    @Test func theSyncToggleWritesArchivingToTheSharedProfile() async throws {
        let fixture = try await fixture()
        defer { fixture.cleanUp() }
        #expect(fixture.library.profile?.archiveEnabled == true)
        fixture.library.setArchiveEnabled(false)
        for await saving in Observations({ @MainActor in fixture.library.isSavingSettings }) where !saving { break }
        #expect(await fixture.cloud.savedProfiles.last?.archiveEnabled == false)
        #expect(fixture.library.profile?.archiveEnabled == false)
        #expect(fixture.library.profile?.languages == DictationProfile.synthetic.languages)
    }

    @Test(.timeLimit(.minutes(1))) func aFailedPublishIsRetriedByTheStore() async throws {
        let root = URL.temporaryDirectory.appending(path: "SyntheticStoreRetry.\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = DictationPublicationCloud()
        let sleeper = DictationRetrySleeper()
        let schedule = PublicationSchedule(sleep: { _ in await sleeper.sleep() }, jitter: { 1 }, networkPaths: { AsyncStream { _ in } })
        let store = try syntheticLibraryStore(at: root, cloud: cloud, schedule: schedule)
        let library = SharedDictationLibrary(directory: root, background: DictationFixtureBackground(), openStore: { _ in store })
        defer { library.cancelPublication() }
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()
        await library.publish()
        #expect(await outcomes.next()?.error == nil)

        let capture = try #require(try await library.prepare(configuration: .init(model: .elevenLabsScribeV2, language: .english)))
        try appendAudio(to: capture)
        await cloud.failCreates(true)
        library.finish(capture)
        let failed = try #require(await outcomes.next())
        #expect(failed.trigger == .request)
        #expect(failed.error == .cloudFailure(domain: CKErrorDomain, code: CKError.networkFailure.rawValue))
        #expect(failed.nextAttempt != nil)
        await library.finishArchiving()
        let attempts = await cloud.createCount
        #expect(try await store.status().pendingCaptureCount == 1)

        await cloud.failCreates(false)
        await sleeper.release()
        let retried = try #require(await outcomes.next())
        #expect(retried.trigger == .retry)
        #expect(retried.error == nil)
        #expect(retried.status?.pendingCaptureCount == 0)
        #expect(await cloud.createCount > attempts)
    }

    @MainActor private struct Fixture {
        let root: URL
        let library: SharedDictationLibrary
        let store: DictationLibraryStore
        let cloud: DictationPublicationCloud
        let background: DictationFixtureBackground
        func cleanUp() {
            library.cancelPublication()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func fixture(finalize: @escaping @Sendable (DictationCaptureWriter) async throws -> Void = { _ = try await $0.finish() }) async throws -> Fixture {
        let root = URL.temporaryDirectory.appending(path: "SyntheticPublication.\(UUID())")
        let cloud = DictationPublicationCloud()
        let store = try syntheticLibraryStore(at: root, cloud: cloud)
        let background = DictationFixtureBackground()
        let library = SharedDictationLibrary(directory: root, background: background, openStore: { _ in store }, finalize: finalize)
        await library.publish()
        background.reset()
        return Fixture(root: root, library: library, store: store, cloud: cloud, background: background)
    }

    private func appendAudio(to capture: SharedDictationLibrary.Capture) throws {
        let writer = try #require(capture.writer)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        audio.frameLength = 4_800
        let samples = try #require(audio.floatChannelData?[0])
        for index in 0..<4_800 { samples[index] = Float(sin(Double(index) * 0.1)) * 0.2 }
        try writer.configure(format: format)
        writer.append(audio)
    }
}

extension DictationProfile {
    static let synthetic = DictationProfile(archiveEnabled: true, preferredModel: TranscriptionModel.elevenLabsScribeV2.libraryID, languages: ["en"], dictionary: [], cleanupEnabled: false, outputLanguage: nil, thinkingLevel: "minimal")
}

func syntheticLibraryStore(at directory: URL, cloud: DictationPublicationCloud, schedule: PublicationSchedule? = nil) throws -> DictationLibraryStore {
    try DictationLibraryStore(directory: directory, source: "synthetic", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud, schedule: schedule)
}

actor DictationPublicationCloud: LibraryCloud {
    private let value: DictationProfile?
    private(set) var profileReads = 0
    private(set) var savedProfiles: [DictationProfile] = []
    var profileSaves: Int { savedProfiles.count }
    private(set) var resultCount = 0
    private(set) var createCount = 0
    private var reachable = true
    private var failsCreates = false
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    init(profile: DictationProfile? = .synthetic) { value = profile }
    func setReachable(_ value: Bool) { reachable = value }
    func failCreates(_ value: Bool) { failsCreates = value }
    func accountIdentifier() throws -> String? {
        guard reachable else { throw CKError(.networkUnavailable) }
        return "synthetic-account"
    }
    func profile() -> DictationProfile? { profileReads += 1; return value }
    func saveProfile(_ profile: DictationProfile) { savedProfiles.append(profile) }
    func holdNextCreate() { holdNext = true }
    func create(_ record: CKRecord) async throws {
        createCount += 1
        if holdNext {
            holdNext = false
            await withCheckedContinuation { held = $0; waiter?.resume(); waiter = nil }
        }
        if Task.isCancelled { throw CancellationError() }
        if failsCreates { throw CKError(.networkFailure) }
        if record.recordType == DictationLibrarySchema.resultRecordType { resultCount += 1 }
    }
    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { held?.resume(); held = nil }
    func missing(_ ids: [CKRecord.ID]) -> Set<CKRecord.ID> { [] }
    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) -> [CKRecord.ID: CKRecord] { [:] }
    func changes(since token: Data?, desiredKeys: [String]) -> LibraryCloudPage { LibraryCloudPage(records: [], deletedCount: 0, token: Data(), moreComing: false) }
    func originalChunk(_ id: CKRecord.ID) throws -> Data { throw DictationLibraryError.invalidRecord(id.recordName) }
}

private actor DictationRetrySleeper {
    private var released = false
    private var sleeping: [CheckedContinuation<Void, Never>] = []
    func sleep() async {
        guard !released else { return }
        await withCheckedContinuation { sleeping.append($0) }
    }
    func release() {
        released = true
        sleeping.forEach { $0.resume() }
        sleeping = []
    }
}

private actor DictationSealingGate {
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { held = $0; waiter?.resume(); waiter = nil } }
    func waitUntilStarted() async {
        if held != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { held?.resume(); held = nil }
}
