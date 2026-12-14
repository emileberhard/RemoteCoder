import SwiftUI

struct ComposerRecordingStrip: View {
    let screen: ChatScreenModel
    let document: ComposerDocument
    @AppStorage(TranscriptionSettings.sendAudioKey) private var sendAudio = false

    @Environment(\.interfaceScale) private var interfaceScale

    var body: some View {
        let recordings = document.recordings
        let isPreparing = screen.isPreparingComposerRecording
        let rowCount = recordings.count + (isPreparing ? 1 : 0)
        if rowCount > 0 {
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(recordings) { span in
                        recordingRow(span)
                    }
                    if isPreparing {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Preparing recording…").scaledFont(.subheadline)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 12)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .scrollDisabled(rowCount <= 3)
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .frame(height: CGFloat(min(3, rowCount)) * rowHeight + CGFloat(min(3, rowCount) - 1) * 4)
            .composerControlHitRegion()
        }
    }

    private var rowHeight: CGFloat { max(44, ControlMetrics.minimumTarget * interfaceScale) }

    private func recordingRow(_ span: ComposerRecordingSpan) -> some View {
        HStack(spacing: 0) {
            Button {
                document.edit(.removeRecording(span.id))
            } label: {
                icon("xmark")
            }
            .buttonStyle(ResponsiveButtonStyle(feedback: .iconPress))
            .tooltip("Remove recording")
            .accessibilityLabel("Remove recording")

            if case .unavailable(let reason) = span.clip {
                Label(reason, systemImage: "waveform.slash")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VoiceDraftPlayer(screen: screen, clip: span.clip)
                    .frame(maxWidth: .infinity)
                if case .transcript = span.clip.sendAction(for: sendAudio ? screen.selectedModel?.dictationInput : .text,
                                                           gatewaySupportsAudio: true, limitReached: false) {
                    Text(span.transcript == nil ? "Audio required" : "Sends text")
                        .scaledFont(.caption).foregroundStyle(.secondary)
                }
            }

            if span.transcript != nil || span.everyone != nil {
                AppMenu(trigger: .icon) {
                    if span.transcript != nil {
                        Button("Convert to text", systemImage: "text.cursor") {
                            document.edit(.convertRecording(span.id, toEveryone: false))
                        }
                    }
                    if span.everyone != nil {
                        Button("Restore Everyone", systemImage: "person.2.wave.2") {
                            document.edit(.convertRecording(span.id, toEveryone: true))
                        }
                    }
                } label: {
                    icon("ellipsis")
                }
                .menuIndicator(.hidden)
                .accessibilityLabel("Recording options")
            }
        }
        .frame(height: rowHeight)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .scaledFont(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: rowHeight, height: rowHeight)
            .contentShape(.rect)
    }
}
