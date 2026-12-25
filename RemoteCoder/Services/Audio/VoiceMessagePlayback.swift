import AVFoundation
import Foundation
import Observation

private actor VoiceMessageEngine {
    private var loaded: (id: UUID, player: AVAudioPlayer)?
    private var owner: UUID?

    func play(_ id: UUID, run: UUID, recording: VoiceMessageRecording, at position: Double, rate: Float) async throws -> Double {
        try Task.checkCancellation()
        if owner != nil {
            loaded?.player.stop()
            owner = run
        }
        let player: AVAudioPlayer
        if let loaded, loaded.id == id {
            player = loaded.player
        } else {
            loaded = nil
            let data = try await recording.audio()
            try Task.checkCancellation()
            player = try AVAudioPlayer(data: data)
            loaded = (id, player)
        }
        try Task.checkCancellation()
        #if os(iOS)
        if owner == nil {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
        }
        #endif
        owner = run
        player.enableRate = true
        player.rate = rate
        player.currentTime = position < player.duration ? position : 0
        guard player.play() else { throw HostFileError.unavailable }
        return player.duration
    }

    func position(_ run: UUID, rate: Float, seek: Double?) -> Double? {
        guard owner == run, let player = loaded?.player, player.isPlaying else { return nil }
        if let seek { player.currentTime = seek }
        if player.rate != rate { player.rate = rate }
        return player.currentTime
    }

    func stop(_ run: UUID, handingTo next: UUID?) {
        guard owner == run else { return }
        loaded?.player.stop()
        owner = next
        guard next == nil else { return }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func release(_ id: UUID) {
        if loaded?.id == id, owner == nil { loaded = nil }
    }
}

@Observable @MainActor final class VoiceMessagePlayback {
    private static let engine = VoiceMessageEngine()
    private static weak var current: VoiceMessagePlayback?
    private let id = UUID()
    private var run: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var seek: Double?
    private(set) var position = 0.0
    private(set) var duration: Double?
    private(set) var loading = false
    private(set) var failed = false
    var rate: Float = 1
    var playing: Bool { run != nil }

    static func interrupt() async {
        let active = current
        active?.pause()
        await active?.task?.value
    }

    func toggle(_ recording: VoiceMessageRecording) {
        if playing {
            pause()
            return
        }
        Self.current?.pause()
        Self.current = self
        let token = UUID()
        run = token
        failed = false
        loading = true
        task = Task {
            do {
                await CaptureRelease.shared.wait()
                try Task.checkCancellation()
                let length = try await Self.engine.play(id, run: token, recording: recording, at: position, rate: rate)
                if run == token {
                    duration = length
                    loading = false
                }
                while run == token {
                    let pending = seek
                    seek = nil
                    let time = await Self.engine.position(token, rate: rate, seek: pending)
                    guard run == token else { break }
                    guard let time else {
                        position = 0
                        break
                    }
                    if seek == nil { position = time }
                    try await Task.sleep(for: .milliseconds(50))
                }
            } catch {
                if run == token { failed = true }
            }
            let successor = Self.current?.run
            await Self.engine.stop(token, handingTo: successor == token ? nil : successor)
            if run == token {
                run = nil
                loading = false
            }
        }
    }

    func move(to time: Double) {
        position = time
        if playing { seek = time }
    }

    func pause() {
        task?.cancel()
        run = nil
        seek = nil
        loading = false
    }

    func close() {
        pause()
        Task { [task, id] in
            await task?.value
            await Self.engine.release(id)
        }
    }
}
