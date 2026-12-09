import Foundation
import Testing

@testable import OsaurusCore

struct AgentReasoningTranslationTests {
    private typealias Choices = AgentGenerationReasoningChoices

    private static func efforts(_ ids: [String]) -> ModelReasoningCapabilities {
        ModelReasoningCapabilities(levels: ids.map { .init(id: $0) }, defaultLevelId: nil)
    }

    /// DeepSeek V4 style: Off is the `instruct` effort and there is no switch.
    private static let instructRail = Choices(
        efforts: efforts(["instruct", "low", "high", "max"]), supportsThinking: false)
    /// Qwen style: a Thinking switch plus a `none`-led effort rail.
    private static let qwenStyle = Choices(
        efforts: efforts(["none", "low", "medium", "high", "xhigh"]), supportsThinking: true)
    /// A Thinking switch and no effort rail.
    private static let switchOnly = Choices(efforts: nil, supportsThinking: true)
    /// Efforts without any Off spelling and no switch.
    private static let effortsOnly = Choices(efforts: efforts(["low", "medium", "high"]), supportsThinking: false)

    @Test("effort None becomes the new model's own Off spelling")
    func noneToInstruct() {
        let result = Self.instructRail.translate(.init(reasoningEffort: "none"))
        #expect(result.settings == .init(reasoningEffort: "instruct"))
        #expect(result.changes == [.translatedOff(to: "Off")])
        #expect(result.clearedLabels.isEmpty)
        #expect(Self.instructRail.reasoningIssue(settings: result.settings) == nil)
    }

    @Test("Thinking off becomes an Off effort when the new model has no switch")
    func thinkingOffToInstruct() {
        let result = Self.instructRail.translate(.init(enableThinking: false))
        #expect(result.settings == .init(reasoningEffort: "instruct"))
        #expect(result.clearedLabels.isEmpty)
    }

    @Test("Thinking off plus effort None collapse into one Off")
    func bothOffCollapse() {
        let result = Self.instructRail.translate(.init(enableThinking: false, reasoningEffort: "none"))
        #expect(result.settings == .init(reasoningEffort: "instruct"))
        #expect(result.clearedLabels.isEmpty)
    }

    @Test("an Off effort prefers the new model's Thinking switch")
    func instructToSwitch() {
        let result = Self.switchOnly.translate(.init(reasoningEffort: "instruct"))
        #expect(result.settings == .init(enableThinking: false))
        #expect(result.changes == [.translatedOff(to: "Thinking off")])
    }

    @Test("values the new model accepts are left alone")
    func supportedValuesUnchanged() {
        let saved = AgentGenerationSettings(topK: 20, enableThinking: false, reasoningEffort: "high")
        let result = Self.qwenStyle.translate(saved)
        #expect(result.settings == saved)
        #expect(!result.isChanged)
    }

    @Test("non-Off efforts are never snapped to a nearby level")
    func unsupportedEffortCleared() {
        let result = Self.instructRail.translate(.init(topK: 20, reasoningEffort: "xhigh"))
        #expect(result.settings == .init(topK: 20))
        #expect(result.clearedLabels == ["Extra High"])
    }

    @Test("Thinking on is cleared when the new model has no switch")
    func thinkingOnCleared() {
        let result = Self.instructRail.translate(.init(enableThinking: true))
        #expect(result.settings == .init())
        #expect(result.clearedLabels == ["Thinking on"])
    }

    @Test("Off is cleared when the new model has no way to turn reasoning off")
    func offWithNoOffSpelling() {
        let result = Self.effortsOnly.translate(.init(enableThinking: false, reasoningEffort: "none"))
        #expect(result.settings == .init())
        #expect(result.clearedLabels == ["Off", "Thinking off"])
        let notice = result.clearedNotice(agentName: "ebuyer", modelName: "Model X")
        #expect(notice?.title == "Reasoning reset for ebuyer")
        #expect(notice?.message.contains("Model X") == true)
    }

    @Test("open-world remotes accept the standard None spelling")
    func openWorldNone() {
        let openWorld = Choices(efforts: nil, supportsThinking: true, allowsUnadvertisedEffort: true)
        let result = openWorld.translate(.init(reasoningEffort: "instruct"))
        #expect(result.settings == .init(enableThinking: false))
        let noSwitch = Choices(efforts: nil, supportsThinking: false, allowsUnadvertisedEffort: true)
        #expect(noSwitch.translate(.init(enableThinking: false)).settings == .init(reasoningEffort: "none"))
    }

    @MainActor
    @Test("the picker judges a remote model by the same rules as dispatch")
    func presentationUsesRemoteRules() {
        let model = "fixture-provider/qwen3-32b"
        let options = ModelProfileRegistry.options(for: model)
        #expect(options.contains { $0.id == "disableThinking" })
        let efforts = ModelProfileRegistry.reasoningCapabilities(for: model)
        let presentation = Choices.resolvedForPresentation(
            modelID: model, isLocal: false, localCapability: .none, efforts: efforts, options: options)
        let dispatch = Choices.resolved(
            modelID: model, localCapability: .none, efforts: efforts, options: options, isLocal: false,
            isOpenWorldRemote: RemoteReasoningPolicy.isOpenWorldRemoteModel(
                modelID: model, providers: RemoteProviderManager.shared.configuration.providers))
        #expect(presentation == dispatch)
        #expect(presentation.reasoningIssue(settings: .init(enableThinking: false)) == nil)
        // Local rules (what the picker used before) wrongly flagged the remote Thinking switch.
        let localRules = Choices.resolved(modelID: model, localCapability: .none, efforts: efforts, options: options)
        #expect(localRules.reasoningIssue(settings: .init(enableThinking: false)) == .thinking)
    }

    @Test("the screenshot agents' saved values repair cleanly on DeepSeek V4.1")
    func screenshotScenario() {
        let dsv41 = Choices(
            efforts: Self.efforts(["instruct", "low", "medium", "high", "xhigh", "max"]), supportsThinking: false)
        for saved in [AgentGenerationSettings(enableThinking: false), .init(reasoningEffort: "none")] {
            #expect(dsv41.reasoningIssue(settings: saved) != nil)
            let result = dsv41.translate(saved)
            #expect(result.clearedLabels.isEmpty)
            #expect(dsv41.reasoningIssue(settings: result.settings) == nil)
        }
    }
}
