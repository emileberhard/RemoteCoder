import SwiftUI
import UniformTypeIdentifiers

struct HTMLVisualExport: Transferable {
    let title: String
    let theme: HTMLVisualTheme
    let reference: HTMLVisualReference
    let documents: HTMLVisualDocumentStore

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { visual in
            let document = try await visual.documents.document(visual.reference)
            let html = await standalone(html: document.html, theme: visual.theme)
            return try await export(document, html: html, title: visual.title)
        }
    }

    @concurrent
    private static func export(_ document: VisualDocument, html: Data, title: String) async throws -> SentTransferredFile {
        let manager = FileManager.default
        let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                     appropriateFor: manager.temporaryDirectory, create: true)
        let safe = title.replacing("/", with: "-").replacing(":", with: "-")
        let name = ["", ".", ".."].contains(safe) ? "Visual" : safe
        var complete = false
        defer { if !complete { try? manager.removeItem(at: folder) } }
        let destination = folder.appending(component: name + (document.files.count > 1 ? ".zip" : ".html"))
        if document.files.count == 1 || document.files.isEmpty {
            try html.write(to: destination)
        } else {
            let root = folder.appending(path: "site", directoryHint: .isDirectory)
            defer { try? manager.removeItem(at: root) }
            for (path, file) in document.files {
                try Task.checkCancellation()
                let url = root.appending(path: path)
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let bytes: Data
                if path == "index.html" { bytes = html } else { bytes = try await document.read(path, file, nil) }
                try bytes.write(to: url, options: .withoutOverwriting)
            }
            var error: NSError?
            var failure: Error?
            NSFileCoordinator().coordinate(readingItemAt: root, options: .forUploading, error: &error) { archive in
                do { try manager.copyItem(at: archive, to: destination) } catch { failure = error }
            }
            if let error = error ?? failure { throw error }
        }
        complete = true
        return SentTransferredFile(destination)
    }

    @concurrent
    static func standalone(html: String, theme: HTMLVisualTheme) async -> Data {
        let variables = theme.variables.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value);" }.joined()
        return Data(("<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><style>:root{"
            + variables + "}" + HTMLVisualTheme.baseCSS
            + "html{overflow:auto!important;background:var(--rc-background)!important}"
            + "</style></head>" + html + "</html>").utf8)
    }
}
