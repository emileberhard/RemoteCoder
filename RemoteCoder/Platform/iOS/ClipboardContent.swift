import CoreTransferable
import Foundation
import UIKit
import UniformTypeIdentifiers

extension Pasteboard {
    @MainActor
    struct Content {
        private(set) var files: [DeferredImportFile] = []
        private(set) var text: [@MainActor () async throws -> String] = []
        private(set) var hasUnsupportedItems = false

        init(_ providers: [NSItemProvider]) {
            for provider in providers {
                let types = provider.registeredContentTypes
                let content = types.filter {
                    !$0.conforms(to: .url) && $0 != .linkPresentationMetadata &&
                        ($0.conforms(to: .data) || $0.conforms(to: .directory))
                }
                let primary = content.first
                let inline = primary.map { provider.isClipboardText($0) } ?? false
                if let primary, !inline {
                    let type = primary.conforms(to: .image) ? AgentImageFiles.preferredType(among: content) ?? primary : primary
                    files.append(.providedFile(provider, type: type))
                } else if types.contains(.fileURL) {
                    files.append(.providedURL(provider))
                } else if types.contains(where: { $0.conforms(to: .url) }) {
                    text.append { try await provider.clipboardValue(URL.self).absoluteString }
                } else if inline {
                    text.append { try await provider.clipboardValue(String.self) }
                } else {
                    hasUnsupportedItems = true
                }
            }
        }
    }
}

private extension NSItemProvider {
    func isClipboardText(_ type: UTType) -> Bool {
        guard preferredPresentationStyle != .attachment, canLoadObject(ofClass: String.self) else { return false }
        if preferredPresentationStyle == .inline { return true }
        if let suggestedName, !(suggestedName as NSString).pathExtension.isEmpty { return false }
        return [UTType.plainText, .utf8PlainText, .utf16PlainText, .utf16ExternalPlainText,
                .html, .rtf, .flatRTFD, .webArchive].contains(type)
    }

    @MainActor
    func clipboardValue<Value: Transferable>(_ type: Value.Type) async throws -> Value {
        try await loaded { delivery in
            loadTransferable(type: type) { result in
                delivery.yield(with: result)
                delivery.finish()
            }
        }
    }
}
