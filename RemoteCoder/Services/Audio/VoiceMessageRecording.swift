import AVFoundation
import CryptoKit
import Foundation

struct VoiceMessageRecording: Sendable {
    @MainActor final class Cache {
        private var items: [[String]: [VoiceMessageRecording]] = [:]

        subscript(thread: String, ids: [String]) -> [VoiceMessageRecording]? {
            get { items[[thread] + ids] }
            set {
                guard let newValue, !newValue.isEmpty, newValue.count <= 64 else { return }
                if items.count >= 64, let key = items.keys.first { items.removeValue(forKey: key) }
                items[[thread] + ids] = newValue
            }
        }
    }

    private struct Clip: Decodable, Sendable {
        let clientId: String
        let ordinal: Int
        let uploadId: String
        let sha256: String
        let path: String
        let bytes: Int64
        let standalone: Bool
        let durationMs: Int?
        let levels: [Float]?
    }

    private struct Reply: Decodable, Sendable {
        let clips: [Clip]
    }

    private enum Source: Sendable {
        case local(URL, String)
        case remote(Clip, GatewayFileDownloadClient)
    }

    private let source: Source
    let duration: Double?
    let levels: [Float]
    let standalone: Bool

    @MainActor static func draft(_ clip: ComposerDictationClip, screen: ChatScreenModel) async throws -> Self {
        switch clip {
        case .staged(let id, let name, let digest, _):
            guard let url = screen.drafts.stagedDictationURL(id: id, fileName: name) else {
                throw HostFileError.unavailable
            }
            return try await local(url, digest: digest)
        case .uploaded(let reference):
            let result = try await read(screen.target, params: [
                "uploadId": .string(reference.uploadId), "sha256": .string(reference.sha256)
            ])
            guard result.count == 1, let recording = result.first,
                  case .remote(let info, _) = recording.source,
                  info.uploadId == reference.uploadId, info.sha256 == reference.sha256 else {
                throw HostFileError.unavailable
            }
            return recording
        case .unavailable: throw HostFileError.unavailable
        }
    }

    @MainActor static func sent(_ ids: [String], thread: String, target: ChatTargetModel) async throws -> [Self] {
        let result = try await read(target, params: [
            "clientIds": .array(ids.map { .string($0) }), "threadId": .string(thread)
        ])
        for item in result {
            guard case .remote(let clip, _) = item.source, ids.contains(clip.clientId) else {
                throw HostFileError.invalidResponse
            }
        }
        return result
    }

    @MainActor private static func read(_ target: ChatTargetModel, params: [String: JSONValue]) async throws -> [Self] {
        let reply: Reply = try await target.gatewayClient.callDecodable(
            method: "dictation/playback/read", params: .object(params), timeout: .seconds(10))
        let files = GatewayFileDownloadClient(host: target.host, routes: target.hostServices.routes)
        return try reply.clips.map { clip in
            guard (0..<ConversationInput.maximumDictationClips).contains(clip.ordinal),
                  (1...GatewayFileDownloadSource.maximumDictationBytes).contains(clip.bytes),
                  clip.durationMs.map({ (1...1_800_000).contains($0) }) != false,
                  (clip.levels?.count ?? 0) <= 64, clip.levels?.allSatisfy({ (0...1).contains($0) }) != false else { throw HostFileError.invalidResponse }
            return Self(source: .remote(clip, files), duration: clip.durationMs.map { Double($0) / 1000 },
                        levels: clip.levels ?? [], standalone: clip.standalone)
        }
    }

    @concurrent static func local(_ url: URL, digest: String) async throws -> Self {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frames = file.length
        guard frames > 0, format.sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw HostFileError.invalidResponse
        }
        var levels = [Float](repeating: 0, count: 64)
        while file.framePosition < frames {
            try Task.checkCancellation()
            let start = file.framePosition
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?.pointee else {
                throw HostFileError.invalidResponse
            }
            let end = start + Int64(buffer.frameLength)
            var cursor = start
            while cursor < end {
                let bin = min(63, Int(cursor * 64 / frames))
                let limit = min(end, (Int64(bin + 1) * frames + 63) / 64)
                let values = UnsafeBufferPointer(start: samples.advanced(by: Int(cursor - start)), count: Int(limit - cursor))
                levels[bin] = values.reduce(levels[bin]) { max($0, abs($1)) }
                cursor = limit
            }
        }
        return Self(source: .local(url, digest), duration: Double(frames) / format.sampleRate,
                    levels: levels, standalone: false)
    }

    @concurrent func audio() async throws -> Data {
        switch source {
        case .local(let file, let digest):
            return try Self.verified(file, digest: digest)
        case .remote(let clip, let files):
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let result = try await files.download(source: .dictation(path: clip.path), knownRevision: nil,
                to: directory, progress: { _ in }, admit: { size in
                    guard size == clip.bytes else { throw HostFileError.invalidResponse }
                })
            guard case .downloaded(_, let url) = result else { throw HostFileError.invalidResponse }
            return try Self.verified(url, digest: clip.sha256)
        }
    }

    private static func verified(_ url: URL, digest: String) throws -> Data {
        try Task.checkCancellation()
        let data = try Data(contentsOf: url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw HostFileError.invalidResponse
        }
        return data
    }
}
