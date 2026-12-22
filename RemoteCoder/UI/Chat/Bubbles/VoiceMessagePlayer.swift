import SwiftUI

struct VoiceDraftPlayer: View {
    let screen: ChatScreenModel
    let clip: ComposerDictationClip
    @State private var recording: VoiceMessageRecording?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        Group {
            if let recording {
                VoiceMessagePlayer(screen: screen, recording: recording, index: 0, sent: false)
            } else if failed {
                Button("Retry preview", systemImage: "arrow.clockwise") { attempt += 1 }
                    .buttonStyle(.plain)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: attempt) {
            failed = false
            do {
                let ready = try await VoiceMessageRecording.draft(clip, screen: screen)
                if !Task.isCancelled { recording = ready }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

struct VoiceMessageContent<Content: View>: View {
    let message: ChatMessage
    let ids: [String]
    let content: Content
    @Environment(\.visualScreen) private var screen
    @Environment(\.transcriptRowVisibility) private var visibility
    @Environment(\.surfaceVisibility) private var surface
    @State private var loaded: [VoiceMessageRecording]?
    @State private var truncated = false
    private var recordings: [VoiceMessageRecording]? {
        if let loaded { return loaded }
        guard let screen, let thread = screen.activeSessionID else { return nil }
        return screen.voiceRecordings[thread, ids]
    }
    @Environment(\.transcriptRowPresentation) private var presentation
    @State private var localExpanded = false

    private var expanded: Bool {
        get { presentation?.timelineExpanded ?? localExpanded }
        nonmutating set {
            if let presentation { presentation.timelineExpanded = newValue } else { localExpanded = newValue }
        }
    }

    private var thread: String? {
        guard screen?.target.isGatewayConnected == true, surface.isVisible, visibility?.isVisible != false else { return nil }
        return screen?.activeSessionID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let screen, let recordings {
                ForEach(recordings.indices, id: \.self) { index in
                    VoiceMessagePlayer(screen: screen, recording: recordings[index], index: index, sent: true)
                }
            }
            if ids.count == 1, recordings?.count == 1, recordings?.first?.standalone == true,
               message.attachments.isEmpty, message.text != ConversationInput.audioOnlyLabel {
                if expanded {
                    content
                    Button("Show less") { expanded = false }
                        .buttonStyle(.plain).foregroundStyle(.tint).scaledFont(.caption)
                } else {
                    Text(message.text).scaledFont(.body).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .background {
                            GeometryReader { preview in
                                let limit = preview.size.height + 1
                                Text(message.text).scaledFont(.body).lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .hidden()
                                    .onGeometryChange(for: Bool.self) { $0.size.height > limit } action: {
                                        truncated = $0
                                    }
                            }
                        }
                        .transcriptTextSelection()
                    if truncated {
                        Button("Show more") { expanded = true }
                            .buttonStyle(.plain).foregroundStyle(.tint).scaledFont(.caption)
                    }
                }
            } else if recordings?.isEmpty != false || message.text != ConversationInput.audioOnlyLabel {
                content
            }
        }
        .task(id: thread) {
            guard let screen, let thread, recordings == nil else { return }
            do {
                for delay in [0, 250, 750] {
                    try await Task.sleep(for: .milliseconds(delay))
                    let clips = try await VoiceMessageRecording.sent(ids, thread: thread, target: screen.target)
                    try Task.checkCancellation()
                    guard thread == screen.activeSessionID else { return }
                    if !clips.isEmpty {
                        screen.voiceRecordings[thread, ids] = clips
                        loaded = clips
                        return
                    }
                }
                loaded = []
            } catch { return }
        }
        .onDisappear { if loaded?.isEmpty == true { loaded = nil } }
    }

}

private struct VoiceMessagePlayer: View {
    let screen: ChatScreenModel
    let recording: VoiceMessageRecording
    let index: Int
    let sent: Bool
    @Environment(\.transcriptRowPresentation) private var presentation
    @State private var ownPlayer = VoiceMessagePlayback()
    @State private var scrubbing: Double?
    @Environment(\.scenePhase) private var phase
    @Environment(\.surfaceVisibility) private var surface

    private var player: VoiceMessagePlayback { presentation?.voicePlayer(index) ?? ownPlayer }
    private var duration: Double { player.duration ?? recording.duration ?? 0 }
    private var position: Double { scrubbing ?? player.position }
    private var time: String {
        if duration == 0 { return "–:––" }
        let seconds = position > 0 || player.playing ? position : duration
        return Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                player.toggle(recording)
            } label: {
                ZStack {
                    Circle().fill(.tint).frame(width: 34, height: 34)
                    if player.loading {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: player.playing ? "pause.fill" : player.failed ? "arrow.clockwise" : "play.fill")
                            .scaledFont(.subheadline.weight(.bold)).foregroundStyle(.white)
                    }
                }
                .frame(width: 40, height: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.playing ? Text("Pause recording") : Text("Play recording"))
            .disabled(screen.target.voice.isRecording || screen.target.realtimeVoice.isActive)
            if player.failed {
                Text("Audio unavailable").scaledFont(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                waveform
                Text(verbatim: time).monospacedDigit().scaledFont(.caption).fixedSize()
                    .foregroundStyle(.secondary)
            }
            if sent {
                Button {
                    player.rate = player.rate == 1 ? 1.5 : player.rate == 1.5 ? 2 : 1
                } label: {
                    Text("\(player.rate, format: .number)×")
                        .scaledFont(.caption.weight(.semibold))
                        .frame(minWidth: 40, minHeight: 26)
                        .background(.quaternary, in: .capsule)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Playback speed")
                .accessibilityValue("\(player.rate, format: .number)×")
            }
        }
        .onChange(of: player.playing) { _, playing in presentation?.setPinned(playing, for: .voiceMessage(index)) }
        .onDisappear {
            presentation?.setPinned(false, for: .voiceMessage(index))
            player.close()
        }
        .onChange(of: surface.isVisible && phase == .active) { _, visible in
            if !visible { player.pause() }
        }
    }

    private var waveform: some View {
        let levels = recording.levels
        let progress = duration > 0 ? position / duration : 0
        return Canvas { context, size in
            let count = max(1, min(64, Int(size.width / 4)))
            let width = size.width / CGFloat(count)
            for i in 0..<count {
                let start = i * levels.count / count
                let end = (i + 1) * levels.count / count
                let height = max(3, size.height * sqrt(CGFloat(levels[start..<end].max() ?? 0)))
                let rect = CGRect(x: width * CGFloat(i), y: (size.height - height) / 2, width: min(3, width), height: height)
                let color = Double(i) / Double(count) < progress ? Color.accentColor : Color.secondary.opacity(0.55)
                context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(color))
            }
        }
        .frame(height: 28)
        .frame(height: 44)
        .overlay {
            Slider(value: Binding(get: { min(position, duration) }, set: { value in
                if scrubbing == nil { player.move(to: value) } else { scrubbing = value }
            }), in: 0...max(0.001, duration)) { editing in
                if editing {
                    scrubbing = player.position
                } else if let value = scrubbing {
                    player.move(to: value)
                    scrubbing = nil
                }
            }
            .opacity(0.02)
            .disabled(duration == 0)
            .accessibilityLabel("Playback position")
            .accessibilityValue(Text(verbatim: time))
        }
    }
}
