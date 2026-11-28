import SwiftUI
import UniformTypeIdentifiers

struct HTMLVisualExport: Transferable {
    let title: String
    let theme: HTMLVisualTheme
    let reference: HTMLVisualReference
    let documents: HTMLVisualDocumentStore

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .html) { visual in
            let html = try await visual.documents.document(visual.reference)
            return standalone(html: html, theme: visual.theme)
        }
        .suggestedFileName { $0.title }
    }

    static func standalone(html: String, theme: HTMLVisualTheme) -> Data {
        let variables = theme.variables.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value);" }.joined()
        return Data(("<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><style>:root{"
            + variables + "}" + HTMLVisualTheme.baseCSS + "</style></head>" + html + "</html>").utf8)
    }
}
