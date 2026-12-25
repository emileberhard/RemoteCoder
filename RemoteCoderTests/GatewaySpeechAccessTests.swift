import Foundation
import Security
import Testing
@testable import RemoteCoder

struct GatewaySpeechAccessTests {
    @Test func dictationKeychainItemsAreDeviceOnlyAndSeparatedByHost() throws {
        let hostID = UUID()
        let first = KeychainGatewayCredentials(scope: .dictation(hostID: hostID))
        let second = KeychainGatewayCredentials(scope: .dictation(hostID: UUID()))
        let account = "dictation-router-v1.\(hostID.uuidString)"
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "emileberhard.RemoteCoder.gateway-configuration",
            kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true]
        defer { SecItemDelete(query as CFDictionary) }
        let data = Data("synthetic-dictation-key".utf8)
        try first.write(data)
        #expect(try first.read() == data)
        #expect(try second.read() == nil)
        var attributesQuery = query
        attributesQuery[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(attributesQuery as CFDictionary, &result) == errSecSuccess)
        let attributes = try #require(result as? [String: Any])
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect(attributes[kSecAttrSynchronizable as String] as? Bool != true)
    }
}
