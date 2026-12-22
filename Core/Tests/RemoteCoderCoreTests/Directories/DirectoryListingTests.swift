import Foundation
import Testing
@testable import RemoteCoderCore

struct DirectoryListingTests {
    @Test func childItemsAreTheVisibleDirectoriesSortedByNameWithAbsolutePaths() {
        let response = CodexAppServerV2.FsReadDirectoryResponse(entries: [
            .init(fileName: "zebra", isDirectory: true),
            .init(fileName: ".git", isDirectory: true),
            .init(fileName: "README.md", isDirectory: false),
            .init(fileName: "apple", isDirectory: true),
        ])

        let listing = DirectoryListing(path: "/home/project", response: response)

        #expect(listing.childItems.map(\.path) == ["/home/project/apple", "/home/project/zebra"])
    }
}
