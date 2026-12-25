import Foundation
import Testing
@testable import RemoteCoderCore

struct BenchmarkStorageScopeTests {
    @Test func aRunIsSeparateFromOtherRunsAndTheLiveAppAndRemovesItsFiles() async throws {
        let other = AppStorageScope.benchmark()
        let bench = AppStorageScope.benchmark()
        #expect(bench.isBenchmark && !AppStorageScope.current.isBenchmark)
        let network = bench.networkConfiguration(.default)
        #expect(network.urlCache == nil && network.httpCookieStorage == nil && network.urlCredentialStorage == nil)
        #expect(Set([bench, other, .current].map(\.hostStorage.root)).count == 3)
        #expect(Set([bench, other, .current].map(\.caches)).count == 3)
        #expect(bench.defaults !== AppStorageScope.current.defaults)
        try FileManager.default.createDirectory(at: bench.hostStorage.root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bench.caches, withIntermediateDirectories: true)
        try await bench.discardBenchmark()
        #expect(!FileManager.default.fileExists(atPath: bench.applicationSupport.path))
        #expect(!FileManager.default.fileExists(atPath: bench.caches.path))
    }
}
