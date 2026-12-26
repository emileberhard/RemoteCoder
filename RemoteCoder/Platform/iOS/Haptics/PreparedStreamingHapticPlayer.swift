import CoreHaptics
import Foundation
import OSLog

@MainActor
final class PreparedStreamingHapticPlayer: HapticStreamingPlaying {
    private enum State { case stopped, starting, ready }
    private var engine: CHHapticEngine?
    private var player: (any CHHapticPatternPlayer)?
    private var state = State.stopped
    private var generation = UUID()
    private var canPlay: @MainActor () -> Bool = { false }
    private let logger = AppLogger(category: "Haptics")
    private let signposter = OSSignposter(subsystem: AppLogger.subsystem, category: "Haptics")

    func prepare(canPlay: @escaping @MainActor () -> Bool) {
        self.canPlay = canPlay
        guard state == .stopped, canPlay() else { return }
        state = .starting
        if let engine {
            start(engine)
            return
        }
        Task.immediate { [weak self, generation] in
            do {
                let engine = try await Self.makeEngine()
                guard let self, self.generation == generation else { return }
                guard self.canPlay() else { return self.cancel() }
                self.engine = engine
                self.start(engine)
            } catch {
                guard let self, self.generation == generation else { return }
                self.logger.notice("Streaming haptic preparation failed: \(error.localizedDescription)")
                self.cancel()
            }
        }
    }

    @concurrent private static func makeEngine() async throws -> sending CHHapticEngine {
        let engine = try CHHapticEngine()
        engine.playsHapticsOnly = true
        engine.isAutoShutdownEnabled = true
        return engine
    }

    private func start(_ engine: CHHapticEngine) {
        let generation = generation
        engine.stoppedHandler = { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                if reason == .idleTimeout {
                    self.generation = UUID()
                    self.state = .stopped
                    self.player = nil
                } else {
                    self.discardEngine()
                }
            }
        }
        engine.resetHandler = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                let canPlay = self.canPlay
                self.discardEngine()
                if canPlay() { self.prepare(canPlay: canPlay) }
            }
        }
        signposter.emitEvent("streaming-engine-start")
        engine.start { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                guard error == nil else {
                    if let error { self.logger.notice("Streaming haptic start failed: \(error.localizedDescription)") }
                    self.cancel()
                    return
                }
                self.state = .ready
                self.signposter.emitEvent("streaming-engine-ready")
            }
        }
    }

    func play(punch: Float) {
        guard state == .ready, canPlay(), let engine else {
            signposter.emitEvent("streaming-word-dropped")
            return
        }
        do {
            let player = try engine.makePlayer(with: Self.pattern(punch: punch))
            try player.start(atTime: CHHapticTimeImmediate)
            self.player = player
            signposter.emitEvent("streaming-word-played", "punch=\(punch)")
        } catch {
            logger.notice("Streaming haptic playback failed: \(error.localizedDescription)")
            cancel()
        }
    }

    private static func pattern(punch: Float) throws -> CHHapticPattern {
        let recipe = StreamingHapticRecipe(punch: punch, variation: .random(in: StreamingHapticRecipe.sharpnessVariation))
        let event = CHHapticEvent(eventType: .hapticTransient, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: recipe.intensity),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: recipe.sharpness),
        ], relativeTime: 0)
        return try CHHapticPattern(events: [event], parameters: [])
    }

    func cancel() {
        canPlay = { false }
        discardEngine()
    }

    private func discardEngine() {
        generation = UUID()
        state = .stopped
        player = nil
        let engine = engine
        self.engine = nil
        engine?.stoppedHandler = { _ in }
        engine?.resetHandler = {}
        engine?.stop(completionHandler: nil)
    }
}
