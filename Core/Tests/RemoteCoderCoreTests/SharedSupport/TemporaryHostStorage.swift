import Foundation
#if canImport(RemoteCoderCore)
@testable import RemoteCoderCore
#else
@testable import RemoteCoder
#endif

struct TemporaryHostStorage: Sendable {
    let storage = HostStorage(root: FileManager.default.temporaryDirectory
        .appending(path: "RemoteCoderCoreTests-\(UUID().uuidString)"))
    nonisolated(unsafe) let defaults: UserDefaults = InMemoryDefaults()

    func cleanUp() {
        try? FileManager.default.removeItem(at: storage.root)
    }
}
