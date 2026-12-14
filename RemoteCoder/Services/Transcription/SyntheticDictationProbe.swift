#if DEBUG
import AVFAudio
import CryptoKit
import DictationLibrary
import Foundation

@MainActor
enum SyntheticDictationProbe {
    nonisolated static let launchArgument = "-dictation-synthetic-capture"

    struct Request: Equatable {
        let text: String
        let sealAfter: Duration
        let onlyMine: Bool
        let offline: Bool

        init?(arguments: [String]) {
            guard arguments.contains(SyntheticDictationProbe.launchArgument) else { return nil }
            func value(_ name: String) -> String? {
                arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            }
            text = value("-dictation-synthetic-text") ?? "Synthetic RemoteCoder dictation \(UUID().uuidString.prefix(8))"
            sealAfter = .seconds(value("-dictation-synthetic-seal-after").flatMap(Int.init) ?? 0)
            onlyMine = arguments.contains("-dictation-synthetic-only-mine")
            offline = arguments.contains("-dictation-synthetic-offline")
        }
    }

    enum Refusal: String, Error {
        case notDevelopment
        case signedEnvironmentDiffers
        case recentGroupMissing
    }

    struct Receipt: Codable, Equatable {
        enum Status: String, Codable {
            case refused, unavailable, notArchived, resultSaved, sealed, published, failed
        }

        struct Result: Codable, Equatable {
            let id: UUID
            let delivery: String?
            let parentResultID: UUID?
            let createdAt: Date
            let model: String
            let text: String
        }

        struct Original: Codable, Equatable {
            let byteCount: Int64
            let sha256: String
            let fileMatches: Bool
        }

        var status: Status
        var detail: String?
        var startedAt: Date
        var captureID: UUID?
        var results: [Result] = []
        var resultSavedAfterMilliseconds: Int?
        var sealRequestedAfterMilliseconds: Int?
        var sealedAfterMilliseconds: Int?
        var published: Bool?
        var original: Original?
    }

    private static var retainedLibrary: SharedDictationLibrary?

    static func launch(_ request: Request, background: any BackgroundExecution) async -> Receipt {
        let root = URL.applicationSupportDirectory.appending(path: "RemoteCoder/dictation-synthetic", directoryHint: .isDirectory)
        let receipts = root.appending(path: "receipts", directoryHint: .isDirectory)
        let configuration: DictationLibraryConfiguration
        do {
            configuration = try admit(info: Bundle.main.infoDictionary ?? [:],
                                      signed: Bundle.main.executableURL.flatMap(SignedEntitlements.read))
        } catch {
            let receipt = Receipt(status: .refused, detail: error.rawValue, startedAt: .now)
            write(receipt, to: receipts)
            return receipt
        }
        let library = SharedDictationLibrary(directory: root.appending(path: "library", directoryHint: .isDirectory),
                                             background: background, recent: configuration.recent)
        retainedLibrary = library
        return await run(request, library: library) { write($0, to: receipts) }
    }

    static func admit(info: [String: Any], signed: [String: Any]?) throws(Refusal) -> DictationLibraryConfiguration {
        guard let configuration = DictationLibraryConfiguration(info: info),
              configuration.environment == DictationLibraryConfiguration.development else { throw .notDevelopment }
        guard signed?["com.apple.developer.icloud-container-environment"] as? String == DictationLibraryConfiguration.development else {
            throw .signedEnvironmentDiffers
        }
        guard configuration.recent != nil else { throw .recentGroupMissing }
        return configuration
    }

    static func run(_ request: Request, library: SharedDictationLibrary, record: (Receipt) -> Void) async -> Receipt {
        let clock = ContinuousClock()
        let started = clock.now
        var receipt = Receipt(status: .unavailable, startedAt: .now)
        func elapsed() -> Int { Int(((clock.now - started) / .milliseconds(1)).rounded()) }
        func finish(_ status: Receipt.Status, _ detail: String? = nil) -> Receipt {
            receipt.status = status
            receipt.detail = detail
            record(receipt)
            return receipt
        }
        if !request.offline { await library.publish() }
        let capture: SharedDictationLibrary.Capture
        do {
            guard let prepared = try await library.prepare(configuration: .init(model: .elevenLabsScribeV2, language: .english)) else {
                return finish(.unavailable, "no dictation plan")
            }
            capture = prepared
        } catch {
            return finish(.failed, String(describing: type(of: error)))
        }
        receipt.captureID = capture.id
        guard let writer = capture.writer else { return finish(.notArchived) }
        do { try appendSyntheticAudio(to: writer) }
        catch { return finish(.failed, String(describing: type(of: error))) }

        let versions = SharedDictationLibrary.resultVersions(
            everyone: request.onlyMine ? request.text + " Synthetic other speaker." : request.text,
            everyoneModel: TranscriptionModel.elevenLabsScribeV2.libraryID,
            filtered: request.onlyMine ? (request.text, TranscriptionModel.azureMAITranscribe2.batchLibraryID) : nil,
            recordingID: capture.id, plan: capture.plan, createdAt: .now)
        receipt.results = versions.map {
            .init(id: $0.id, delivery: $0.delivery?.rawValue, parentResultID: $0.parentResultID,
                  createdAt: $0.createdAt, model: $0.model, text: $0.text)
        }
        library.archive(versions)
        await library.finishArchiving()
        receipt.resultSavedAfterMilliseconds = elapsed()
        _ = finish(.resultSaved)

        try? await Task.sleep(for: request.sealAfter)
        receipt.sealRequestedAfterMilliseconds = elapsed()
        library.finish(capture)
        await library.finishArchiving()
        receipt.sealedAfterMilliseconds = elapsed()
        do {
            guard let entry = try await library.entry(for: capture.id), let url = entry.originalURL,
                  let sha256 = entry.capture.originalSHA256, let byteCount = entry.capture.originalByteCount else {
                return finish(.failed, "sealed original unavailable")
            }
            let data = try Data(contentsOf: url)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            receipt.original = .init(byteCount: byteCount, sha256: sha256,
                                     fileMatches: Int64(data.count) == byteCount && digest == sha256.lowercased())
            _ = finish(.sealed)
            guard !request.offline else { return receipt }
            await library.publish()
            receipt.published = try await library.entry(for: capture.id)?.published
            return finish(receipt.published == true ? .published : .sealed)
        } catch {
            return finish(.failed, String(describing: type(of: error)))
        }
    }

    private static func appendSyntheticAudio(to writer: DictationCaptureWriter) throws {
        let frames: AVAudioFrameCount = 96_000
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.floatChannelData?[0] else { throw CocoaError(.featureUnsupported) }
        buffer.frameLength = frames
        for index in 0..<Int(frames) { samples[index] = Float(sin(Double(index) * 2 * .pi * 440 / 48_000)) * 0.2 }
        try writer.configure(format: format)
        writer.append(buffer)
    }

    private static func write(_ receipt: Receipt, to directory: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)))
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try encoder.encode(receipt)
            if let id = receipt.captureID { try data.write(to: directory.appending(path: "\(id.uuidString).json"), options: .atomic) }
            try data.write(to: directory.appending(path: "latest.json"), options: .atomic)
        } catch {
            AppLogger(category: "DictationLibrary").error("synthetic dictation receipt not written error=\(String(describing: type(of: error)))")
        }
    }
}

enum SignedEntitlements {
    static func read(executable: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: executable, options: .mappedIfSafe) else { return nil }
        return parse(data)
    }

    static func parse(_ data: Data) -> [String: Any]? {
        guard data.count >= 32, data.word(at: 0, bigEndian: false) == 0xFEED_FACF else { return nil }
        var offset = 32
        for _ in 0..<data.word(at: 16, bigEndian: false) {
            guard offset + 16 <= data.count else { return nil }
            let size = Int(data.word(at: offset + 4, bigEndian: false))
            if data.word(at: offset, bigEndian: false) == 0x1D {
                return entitlements(in: data, superBlob: Int(data.word(at: offset + 8, bigEndian: false)))
            }
            guard size >= 8 else { return nil }
            offset += size
        }
        return nil
    }

    private static func entitlements(in data: Data, superBlob start: Int) -> [String: Any]? {
        guard start + 12 <= data.count, data.word(at: start, bigEndian: true) == 0xFADE_0CC0 else { return nil }
        for index in 0..<Int(data.word(at: start + 8, bigEndian: true)) {
            let slot = start + 12 + index * 8
            guard slot + 8 <= data.count else { return nil }
            guard data.word(at: slot, bigEndian: true) == 5 else { continue }
            let blob = start + Int(data.word(at: slot + 4, bigEndian: true))
            guard blob + 8 <= data.count, data.word(at: blob, bigEndian: true) == 0xFADE_7171 else { return nil }
            let length = Int(data.word(at: blob + 4, bigEndian: true))
            guard length >= 8, blob + length <= data.count else { return nil }
            let start = data.startIndex + blob + 8
            let payload = data[start..<(data.startIndex + blob + length)]
            return try? PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any]
        }
        return nil
    }
}

private extension Data {
    func word(at offset: Int, bigEndian: Bool) -> UInt32 {
        let value = withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        return bigEndian ? UInt32(bigEndian: value) : UInt32(littleEndian: value)
    }
}
#endif
