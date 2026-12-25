import Foundation
import Testing
@testable import RemoteCoderCore

struct BuildIdentityTests {
    private let commit = "1a2b3c4d0123456789abcdef0123456789abcdef"

    @Test func releaseAppIncludesBuildNumberAndFullCommit() {
        let identity = BuildIdentity(info: [
            "CFBundleShortVersionString": "3.20.0", "CFBundleVersion": "3020000",
            "RemoteCoderSourceCommit": commit, "RemoteCoderSourceModified": "false",
        ])
        #expect(identity.display == "3.20.0 (3020000) · 1a2b3c4d")
        #expect(identity.commit == commit)
        #expect(identity.modified == false)
    }

    @Test func modifiedOrIncompleteAppCannotClaimRelease() {
        let modified = BuildIdentity(info: [
            "CFBundleShortVersionString": "3.20.0", "RemoteCoderSourceCommit": commit,
            "RemoteCoderSourceModified": "true",
        ])
        #expect(modified.display == "Dev · 1a2b3c4d (modified)")
        let development = BuildIdentity(info: [
            "CFBundleShortVersionString": "0.0.0", "RemoteCoderSourceCommit": commit, "RemoteCoderSourceModified": "false",
        ])
        #expect(development.version == "dev")
        #expect(development.display == "Dev · 1a2b3c4d")
        let unknown = BuildIdentity(info: ["CFBundleShortVersionString": "3.20.0", "RemoteCoderSourceModified": "false"])
        #expect(unknown.display == "Dev")
        #expect(BuildIdentity(info: [:]).modified == nil)
        for value in ["", "unrecorded", "1a2b3c4d", String(repeating: "g", count: 40)] {
            let unrecorded = BuildIdentity(info: ["RemoteCoderSourceCommit": value, "RemoteCoderSourceModified": "unrecorded"])
            #expect(unrecorded.commit == nil && unrecorded.modified == nil && unrecorded.display == "Dev")
        }
    }

    @Test func gatewayReleaseDecodesWithoutAppBuildNumber() throws {
        let data = Data("{\"version\":\"3.20.0\",\"commit\":\"\(commit)\",\"modified\":false}".utf8)
        let identity = try JSONDecoder().decode(BuildIdentity.self, from: data)
        #expect(identity.display == "3.20.0 · 1a2b3c4d")
        #expect(identity.commit == commit)
    }

    @Test func gatewayUnknownValuesRemainUnknown() throws {
        let identity = try JSONDecoder().decode(BuildIdentity.self, from: Data(#"{"version":"dev","commit":null,"modified":null}"#.utf8))
        #expect(identity.commit == nil)
        #expect(identity.modified == nil)
        #expect(identity.display == "Dev")
    }

    @Test(arguments: [
        #"{"version":"3.20.0","commit":null,"modified":false}"#,
        #"{"version":"3.20.0","commit":"1a2b3c4d0123456789abcdef0123456789abcdef","modified":true}"#,
        #"{"version":"3.1000.0","commit":"1a2b3c4d0123456789abcdef0123456789abcdef","modified":false}"#,
    ])
    func invalidGatewayReleaseIsRejected(json: String) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(BuildIdentity.self, from: Data(json.utf8))
        }
    }
}
