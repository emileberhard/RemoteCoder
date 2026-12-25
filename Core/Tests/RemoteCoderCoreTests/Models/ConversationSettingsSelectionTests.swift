import Foundation
import Testing

@testable import RemoteCoderCore

struct ConversationSettingsSelectionTests {
    private static let codex = ModelOption(
        id: "gpt-a", displayName: "GPT A", reasoningEfforts: [.low, .high], supportsFastMode: true,
        supportsDaybreakBlue: false,
        acceptsImages: true, provider: .codex, modelProvider: nil, isListed: true, supportsUltrafast: true)
    private static let otherCodex = ModelOption(
        id: "gpt-b", displayName: "GPT B", reasoningEfforts: [.low, .high], supportsFastMode: false,
        supportsDaybreakBlue: false,
        acceptsImages: true, provider: .codex, modelProvider: nil, isListed: true)

    private func fresh() -> ConversationSettingsSelection {
        ConversationSettingsSelection(model: Self.codex, reasoning: .automatic, fastMode: .selection(nil))
    }

    private func claude(_ id: String) throws -> ModelOption {
        try #require(ClaudeModelCatalog.model(for: id))
    }

    private func resolve(_ modelID: String, _ effort: String?, _ reportedSpeed: ConversationSpeed?) -> ModelOption? {
        [Self.codex, Self.otherCodex].first { $0.id == modelID } ?? ClaudeModelCatalog.model(for: modelID)
    }

    private func thread(on model: ModelOption, extra: String) throws -> ConversationHeader {
        try ThreadFixture.basic("thread-1", updatedAt: 1000, fields: [
            "model": model.id, "extra": try JSONSerialization.jsonObject(with: Data(extra.utf8)),
        ])
    }

    private func saved(_ speed: ConversationSpeed, on model: ModelOption) -> ConversationMetadata {
        ConversationMetadata(sessionID: "thread-1", modelID: model.id, reasoningSelectionID: "effort-high",
                             fastModeEnabled: speed == .fast, source: .selection, updatedAt: Date(timeIntervalSince1970: 2000))
    }

    @Test func choosingBumpsTheRevisionAndChoosingForAConversationMakesItReady() {
        var selection = fresh()
        selection.beginLoading()
        selection.choose(model: Self.otherCodex, reasoning: .effort(.high), fastMode: .selection(.fast))
        #expect(selection.revision == 1)
        #expect(selection.model == Self.otherCodex)
        #expect(selection.reasoning == .effort(.high))
        #expect(selection.fastMode == .selection(.fast))
        #expect(selection.isLoading)
        selection.chooseForConversation(model: Self.codex, reasoning: .automatic, fastMode: .selection(.standard))
        #expect(selection.revision == 2)
        #expect(selection.isReady)
        selection.adopt(model: Self.otherCodex, reasoning: .effort(.low), fastMode: .selection(.standard))
        selection.adoptModel(Self.codex)
        selection.restore(model: Self.otherCodex, reasoning: .automatic, fastMode: .selection(nil))
        #expect(selection.revision == 2)
        #expect(selection.model == Self.otherCodex)
        selection.remember(.effort(.high), for: Self.codex)
        #expect(selection.rememberedReasoning(for: Self.codex) == .effort(.high))
        #expect(selection.rememberedReasoning(for: Self.otherCodex) == nil)
    }

    @Test func observingBumpsTheRevisionOnlyWhenTheChoiceChanged() {
        var selection = fresh()
        selection.observe(model: Self.codex, reasoning: .effort(.high), speedState: selection.fastMode.observing(.fast))
        #expect(selection.revision == 1)
        selection.observe(model: Self.codex, reasoning: .effort(.high), speedState: selection.fastMode.observing(.fast))
        #expect(selection.revision == 1)
        #expect(selection.fastMode == .readback(.fast, remembered: nil))
        selection.observe(model: Self.codex, reasoning: .effort(.high), speedState: selection.fastMode.observing(.standard))
        #expect(selection.revision == 2)
    }

    @Test func aTierReadbackIsAcceptedOnlyForTheRevisionItWasReadAt() {
        var selection = fresh()
        let extra = CodexAppServerV2.ThreadExtra(serviceTier: "priority")
        selection.choose(model: Self.codex, reasoning: .automatic, fastMode: .readback(nil, remembered: .fast))
        let staleRevision = selection.acceptTierReadback(extra, expectedRevision: 0)
        #expect(!staleRevision)
        let missingTier = selection.acceptTierReadback(nil, expectedRevision: 1)
        #expect(!missingTier)
        #expect(selection.fastMode == .readback(nil, remembered: .fast))
        let accepted = selection.acceptTierReadback(extra, expectedRevision: 1)
        #expect(accepted)
        #expect(selection.fastMode.selection == extra.speedSelection)
        #expect(selection.fastMode.remembered == .fast)
    }

    @Test(arguments: [
        (#"{"serviceTier":"priority"}"#, .standard, true, .set(.fast)),
        (#"{"serviceTier":"default"}"#, .fast, false, .clear),
        (#"{"serviceTier":null}"#, .fast, false, .clear),
        (#"{"serviceTier":"flex"}"#, .fast, nil, nil),
        (#"{"serviceTier":"future"}"#, .fast, nil, nil),
    ] as [(String, ConversationSpeed, Bool?, CodexAppServerV2.ServiceTierOverride?)])
    func aReportedTierWinsOverTheSavedAndTheChosenSpeed(
        extra: String, other: ConversationSpeed, fast: Bool?, override: CodexAppServerV2.ServiceTierOverride?
    ) throws {
        let thread = try thread(on: Self.codex, extra: extra)
        var restored = fresh()
        restored.restore(from: thread, saved: saved(other, on: Self.codex), resolveOption: resolve)
        #expect(restored.fastModeSelection == fast)
        #expect(restored.serviceTierOverride == override)

        var resumed = fresh()
        resumed.choose(model: Self.codex, reasoning: .automatic, fastMode: .selection(other))
        let accepted = resumed.acceptTierReadback(thread.extra, expectedRevision: resumed.revision)
        #expect(accepted)
        #expect(resumed.fastModeSelection == fast)
        #expect(resumed.serviceTierOverride == override)
    }

    @Test func aMissingTierStaysUnknownUntilASpeedIsChosen() throws {
        var selection = fresh()
        selection.restore(from: try thread(on: Self.codex, extra: "{}"), saved: nil, resolveOption: resolve)
        #expect(selection.fastModeSelection == nil)
        #expect(selection.serviceTierOverride == nil)
        let chosen = selection.fastMode.choosing(.standard)
        #expect(chosen.selection == .standard)
        #expect(chosen.tierOverride(for: Self.codex) == .clear)
    }

    @Test(arguments: ["{}", #"{"serviceTier":"flex"}"#, #"{"serviceTier":"future"}"#, #"{"serviceTier":null}"#],
          [ConversationSpeed.standard, .fast])
    func aModelWithoutFastKeepsTheSavedSpeedForTheNextCapableModel(extra: String, saved speed: ConversationSpeed) throws {
        var selection = fresh()
        let thread = try thread(on: Self.otherCodex, extra: extra)
        selection.restore(from: thread, saved: saved(speed, on: Self.otherCodex), resolveOption: resolve)
        let reportsStandard = thread.extra?.hasServiceTier == true && thread.extra?.serviceTier == nil
        #expect(selection.fastModeSelection == (reportsStandard ? false : nil))
        #expect(selection.serviceTierOverride == (reportsStandard ? .clear : nil))
        #expect(selection.fastMode.remembered == speed)
        let capable = selection.fastMode.changingModel(from: Self.otherCodex, to: Self.codex)
        #expect(capable.selection == speed)
        #expect(capable.tierOverride(for: Self.codex) == (speed == .fast ? .set(.fast) : .clear))
    }

    @Test(arguments: [
        (ConversationSpeedState.readback(.fast, remembered: nil), ConversationSpeed.fast),
        (.readback(.standard, remembered: .fast), .standard),
    ])
    func fastReturnsAfterAModelThatCannotRunIt(state: ConversationSpeedState, shown: ConversationSpeed) {
        let unsupported = state.changingModel(from: Self.codex, to: Self.otherCodex)
        #expect(unsupported.selection == shown)
        #expect(unsupported.tierOverride(for: Self.otherCodex) == .clear)
        #expect(unsupported.remembered == .fast)
        let back = unsupported.changingModel(from: Self.otherCodex, to: Self.codex)
        #expect(back.selection == .fast)
        #expect(back.tierOverride(for: Self.codex) == .set(.fast))
    }

    @Test(arguments: [ConversationSpeed.standard, .fast])
    func anUnrepresentableLiveTierIsOneNewUnknownChoice(previous: ConversationSpeed) throws {
        let flex = CodexAppServerV2.ThreadExtra(serviceTier: "flex").speedSelection
        let future = CodexAppServerV2.ThreadExtra(serviceTier: "future").speedSelection
        var selection = fresh()
        selection.choose(model: Self.otherCodex, reasoning: .automatic, fastMode: .selection(previous))
        let chosen = selection.revision
        selection.observe(model: Self.otherCodex, reasoning: .automatic, speedState: selection.fastMode.observing(flex))
        #expect(selection.revision == chosen + 1)
        #expect(selection.fastMode == .readback(nil, remembered: previous))
        #expect(selection.serviceTierOverride == nil)
        selection.observe(model: Self.otherCodex, reasoning: .automatic, speedState: selection.fastMode.observing(future))
        #expect(selection.revision == chosen + 1)
        #expect(!selection.fastMode.hasSameChoice(as: .selection(.standard)))
    }

    @Test func ultrafastReadbackSurvivesReasoningChangesAndRestoresAcrossModels() throws {
        var selection = fresh()
        let thread = try ThreadFixture.basic("thread-1", updatedAt: 1000, fields: [
            "model": Self.codex.id, "reasoningEffort": "high", "extra": ["serviceTier": "ultrafast"]
        ])
        #expect(selection.restore(from: thread, saved: nil, resolveOption: resolve) == .thread)
        #expect(selection.speedSelection == .ultrafast)
        let absent = try JSONDecoder().decode(CodexAppServerV2.ThreadExtra.self, from: Data("{}".utf8))
        #expect(selection.fastMode.reading(absent) == selection.fastMode)
        let update = ConversationSettingsUpdate(threadID: thread.id, model: Self.codex,
            reasoning: .effort(.low), speedState: selection.fastMode)
        #expect(update.serviceTier == .set(.ultrafast))
        #expect(selection.fastMode.tierOverride(for: Self.otherCodex) == nil)
        let unsupported = selection.fastMode.changingModel(from: Self.codex, to: Self.otherCodex)
        #expect(unsupported.tierOverride(for: Self.otherCodex) == .clear)
        #expect(unsupported.remembered == .ultrafast)
        #expect(unsupported.changingModel(from: Self.otherCodex, to: Self.codex).selection == .ultrafast)
    }

    @Test func anOlderClientsSpeedChoiceOverridesTheUltrafastDefault() throws {
        let defaults = InMemoryDefaults()
        NewChatDefaults.recordSpeed(.ultrafast, defaults: defaults)
        #expect(NewChatDefaults.speed(defaults: defaults) == .ultrafast)
        defaults.set(false, forKey: "codex.fastModeEnabled")
        #expect(NewChatDefaults.speed(defaults: defaults) == .standard)
        defaults.set(true, forKey: "codex.fastModeEnabled")
        #expect(NewChatDefaults.speed(defaults: defaults) == .fast)
    }

    @Test func loadingFailsOnlyWhileLoading() {
        var selection = fresh()
        selection.failUnlessConfirmed("offline")
        #expect(selection.unavailableMessage == nil)
        selection.beginLoading()
        #expect(selection.fastMode == .readback(nil, remembered: nil))
        selection.failUnlessConfirmed("offline")
        #expect(selection.unavailableMessage == "offline")
        #expect(!selection.isReady)
        selection.markReady()
        #expect(selection.isReady)
    }

    @Test func aRecentCodexSelectionKeepsOnlyTheRememberedTier() throws {
        var selection = fresh()
        selection.showRecent(model: Self.codex, reasoning: .effort(.low), fastMode: .selection(.fast))
        #expect(selection.fastMode == .readback(nil, remembered: .fast))
        selection.showRecent(model: try claude(ClaudeModelCatalog.opusModelID), reasoning: .automatic, fastMode: .selection(.standard))
        #expect(selection.fastMode == .selection(.standard))
        #expect(selection.isReady)
    }

    @Test func onlyClaudeOpusSendsTheFastTier() throws {
        var selection = fresh()
        selection.choose(model: try claude(ClaudeModelCatalog.opusModelID), reasoning: .automatic, fastMode: .selection(.fast))
        #expect(selection.serviceTierOverride == .set(.fast))
        selection.choose(model: try claude(ClaudeModelCatalog.sonnetModelID), reasoning: .automatic, fastMode: .selection(.fast))
        #expect(selection.serviceTierOverride == .clear)
    }

    @Test func aLoadedThreadRestoresWhatTheServerReports() throws {
        var selection = fresh()
        let thread = try ThreadFixture.basic("thread-1", updatedAt: 1000, fields: ["model": "gpt-b", "reasoningEffort": "high"])
        let saved = ConversationMetadata(sessionID: "thread-1", modelID: "gpt-b", reasoningSelectionID: "automatic",
                                         fastModeEnabled: true, source: .runtime, updatedAt: Date(timeIntervalSince1970: 2000))
        #expect(selection.restore(from: thread, saved: saved, resolveOption: resolve) == .thread)
        #expect(selection.model == Self.otherCodex)
        #expect(selection.reasoning == .automatic)
        #expect(selection.fastMode == .readback(nil, remembered: .fast))
        #expect(selection.revision == 0)
    }

    @Test func aServerReportedLevelReplacesAnyOtherSavedChoice() throws {
        var selection = fresh()
        let thread = try ThreadFixture.basic("thread-1", updatedAt: 1000, fields: ["model": "gpt-a", "reasoningEffort": "low"])
        let saved = ConversationMetadata(sessionID: "thread-1", modelID: "gpt-b", reasoningSelectionID: "automatic",
                                         source: .runtime, updatedAt: Date(timeIntervalSince1970: 2000))
        selection.restore(from: thread, saved: saved, resolveOption: resolve)
        #expect(selection.reasoning == .effort(.low))
    }

    @Test func anUnloadedClaudeThreadYieldsToANewerExplicitSelection() throws {
        var selection = fresh()
        let thread = try ThreadFixture.basic("claude_1", updatedAt: 1000, fields: ["model": "opus", "reasoningEffort": "low"])
        let saved = ConversationMetadata(sessionID: "claude_1", modelID: "sonnet", reasoningSelectionID: "effort-high",
                                         fastModeEnabled: false, source: .selection, updatedAt: Date(timeIntervalSince1970: 1000.75))
        #expect(selection.restore(from: thread, saved: saved, resolveOption: resolve) == .savedSelection)
        #expect(selection.model == (try claude(ClaudeModelCatalog.sonnetModelID)))
        #expect(selection.reasoning == .effort(.high))
        #expect(selection.fastMode == .selection(.standard))
    }

    @Test(arguments: [
        ("opus", nil, .effort(.high)),
        ("opus", "low", .effort(.low)),
        ("sonnet", nil, .automatic),
    ] as [(String, String?, ReasoningSelection)])
    func retainedObservedEffortIsUsedOnlyWhenThreadReadbackIsUnavailable(modelID: String, effort: String?, expected: ReasoningSelection) throws {
        var selection = fresh()
        var fields: [String: Any] = ["model": modelID]
        if let effort { fields["reasoningEffort"] = effort }
        let thread = try ThreadFixture.basic("claude_1", updatedAt: 1000, fields: fields)
        let observed = ConversationMetadata(sessionID: thread.id, modelID: "opus", reasoningSelectionID: "effort-high",
            updatedAt: Date(timeIntervalSince1970: 2000))
        #expect(selection.restore(from: thread, saved: observed, resolveOption: resolve) == .thread)
        #expect(selection.model == (try claude(modelID)))
        #expect(selection.reasoning == expected)
    }

    @Test func aModelThatDoesNotResolveLeavesTheSelectionUntouched() throws {
        var selection = fresh()
        let before = selection
        let thread = try ThreadFixture.basic("thread-1", updatedAt: 1000, fields: ["model": "gone"])
        #expect(selection.restore(from: thread, saved: nil, resolveOption: resolve) == nil)
        #expect(selection == before)
    }
}
