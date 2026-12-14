import Foundation
import SwiftData

enum ComposerDictationDelivery: Sendable {
    case unfiltered(String)
    case filtered(String, everyone: String)
    case recorded(String, ComposerDictationClip)

    var text: String {
        switch self { case .unfiltered(let text), .filtered(let text, _), .recorded(let text, _): text }
    }
}

enum ComposerDictationClip: Codable, Equatable, Sendable {
    case staged(id: UUID, fileName: String, sha256: String)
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
        case _ where mode == .text:
            .transcript(reason: nil)
        case _ where limitReached:
            .transcript(reason: ConversationInput.dictationLimitReason)
        case _ where !gatewaySupportsAudio || (mode != .direct && mode != .file):
            .transcript(reason: "Audio input is unavailable for this destination.")
        case .staged(let id, let name, let digest):
            .upload(id: id, fileName: name, sha256: digest)
        case .uploaded(let reference):
            .attach(reference)
        }
    }

    var stagedID: UUID? {
        if case .staged(let id, _, _) = self { id } else { nil }
    }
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
