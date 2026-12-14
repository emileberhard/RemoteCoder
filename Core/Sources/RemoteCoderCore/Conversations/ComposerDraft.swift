import Foundation
import SwiftData

enum ComposerDictationClip: Codable, Equatable, Sendable {
    case staged(id: UUID, fileName: String, sha256: String, directOnly: Bool?)
    case uploaded(DictationUploadReference)
    case unavailable(String)

    enum SendAction: Equatable {
        case upload(id: UUID, fileName: String, sha256: String)
        case attach(DictationUploadReference)
        case transcript(reason: String?)
    }

    func sendAction(for mode: DictationInputMode?, gatewaySupportsAudio: Bool, limitReached: Bool) -> SendAction {
        switch self {
        case .unavailable(let reason):
            .transcript(reason: reason)
        case .staged(_, _, _, true) where mode == .file:
            .transcript(reason: nil)
        case _ where mode == .text:
            .transcript(reason: nil)
        case _ where limitReached:
            .transcript(reason: ConversationInput.dictationLimitReason)
        case _ where !gatewaySupportsAudio || (mode != .direct && mode != .file):
            .transcript(reason: "Audio input is unavailable for this destination.")
        case .staged(let id, let name, let digest, _):
            .upload(id: id, fileName: name, sha256: digest)
        case .uploaded(let reference):
            .attach(reference)
        }
    }

    var diagnosticID: String {
        switch self {
        case .staged(let id, _, _, _): id.uuidString
        case .uploaded(let reference): reference.uploadId
        case .unavailable: "unavailable"
        }
    }

    var stagedID: UUID? {
        if case .staged(let id, _, _, _) = self { id } else { nil }
    }
}

struct ComposerRecordingSpan: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let transcript: String?
    let everyone: String?
    let clip: ComposerDictationClip

    var text: String { transcript ?? ConversationInput.audioOnlyLabel }
}

struct ComposerDictationRestore: Codable, Equatable, Sendable {
    var location: Int
    let length: Int
    var everyone: String?
    var clip: ComposerDictationClip?

    var end: Int { location + length }

    func shifted(by distance: Int) -> Self {
        var shifted = self
        shifted.location += distance
        return shifted
    }
}

@Model
final class ComposerDraft {
    @Attribute(.unique) var destination: String
    var id: UUID
    var text: String
    @Attribute(.codable, .externalStorage) var attachments: [ComposerAttachment]
    var revision: Int
    @Attribute(.codable, .externalStorage) var documentContent: ComposerDocumentContent?
    @Attribute(.codable) var dictationRestores: [ComposerDictationRestore]?
    var modifiedAt: Date?
    @Attribute(.codable) var newChat: NewChatSetup?
    @Transient var document: ComposerDocument?
    @Transient var isDiscarded = false

    init(destination: String) {
        self.destination = destination
        id = UUID()
        text = ""
        attachments = []
        revision = 0
        documentContent = nil
        dictationRestores = nil
        modifiedAt = nil
        newChat = nil
        document = nil
    }
}

@Model
final class DictationReceipt {
    @Attribute(.unique) var recordingID: UUID
    var receivedAt: Date

    init(recordingID: UUID, receivedAt: Date) {
        self.recordingID = recordingID
        self.receivedAt = receivedAt
    }
}

@Model
final class DraftImportReceipt {
    @Attribute(.unique) var sourceDraftID: UUID

    init(sourceDraftID: UUID) {
        self.sourceDraftID = sourceDraftID
    }
}
