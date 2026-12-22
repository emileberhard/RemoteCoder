import Foundation
import Testing
@testable import RemoteCoderCore

struct WorkingDirectoryPathFormatterTests {
    @Test func testDisplayPathPreservesFullHomeRelativePath() {
        let path = "/Users/developer/projects/clients/RemoteCoder/host-daemon-rs"

        #expect(WorkingDirectoryPathFormatter.displayPath(path, remoteHomePath: "/Users/developer") == "~/projects/clients/RemoteCoder/host-daemon-rs")
        #expect(WorkingDirectoryPathFormatter.condensedPath(path, remoteHomePath: "/Users/developer") == "~/RemoteCoder/host-daemon-rs")
        let sibling = "/Users/developery/projects/RemoteCoder"
        #expect(WorkingDirectoryPathFormatter.displayPath(sibling, remoteHomePath: "/Users/developer") == sibling)
    }
}
