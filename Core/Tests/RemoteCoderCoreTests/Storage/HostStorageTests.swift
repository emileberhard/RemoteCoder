import Foundation
import Testing
@testable import RemoteCoderCore

struct HostStorageTests {
    @Test func existingDeviceHostAndAccountPathsStayStable() throws {
        let host = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let account = try #require(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let root = URL.applicationSupportDirectory.appending(path: "RemoteCoder")
        #expect(HostStorage.live.directory(for: .device).path == root.path)
        #expect(HostStorage.live.directory(for: .host(host)).path == root.appending(path: "hosts/\(host.uuidString)").path)
        #expect(HostStorage.live.directory(for: .account(host: host, account: account)).path
            == root.appending(path: "hosts/\(host.uuidString)/accounts/\(account.uuidString)").path)
    }
}
