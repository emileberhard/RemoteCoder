import Foundation
import Testing
@testable import RemoteCoderCore

struct BenchmarkPlanValidationTests {
    private func plan(changes: [String: Any]) throws -> BenchPlan {
        var input: [String: Any] = ["label": "fixture", "host": "6A71F6AF-4C5B-47F8-8A59-CFE189450A44",
            "thread": "fixture-thread", "width": 1100, "height": 760,
            "expectedDisplay": ["width": 1797, "height": 1162, "scale": 2, "maximumFramesPerSecond": 120], "pointerX": 0.5, "pointerY": 0.5,
            "settleSeconds": 1, "tailSeconds": 1, "warmup": [], "gestures": [],
            "capture": "none", "delivery": "app", "quit": true]
        input.merge(changes) { _, replacement in replacement }
        return try JSONDecoder().decode(BenchPlan.self, from: JSONSerialization.data(withJSONObject: input))
    }

    @Test func windowRestorationArgumentsAreRequired() throws {
        try BenchPlan.validateLaunch(["-rcPerfBench", "{}", "-ApplePersistenceIgnoreState", "YES",
                                      "-NSQuitAlwaysKeepsWindows", "NO"])
        for input in [["-rcPerfBench", "{}"], ["-ApplePersistenceIgnoreState", "NO", "-NSQuitAlwaysKeepsWindows", "NO"],
            ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "YES"]] {
            #expect(throws: (any Error).self) { try BenchPlan.validateLaunch(input) }
        }
    }

    @Test func invalidPathsGeometryAndGesturesAreRejected() throws {
        for changes: [String: Any] in [["label": "../original"], ["width": 0], ["pointerX": 2],
            ["thread": "  "], ["tailSeconds": -1], ["gestures": [["velocity": 1200, "dragSeconds": 1,
                "eased": true, "momentum": false, "pauseSeconds": -1]]]] {
            let input = try plan(changes: changes)
            #expect(throws: (any Error).self) { try input.validate() }
        }
    }
}
