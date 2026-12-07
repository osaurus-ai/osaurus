import Testing

@testable import OsaurusCore

struct AgentReasoningModelSwitchPresentationTests {
    private let efforts = ModelReasoningCapabilities(
        levels: ["low", "xhigh"].map { .init(id: $0) }, defaultLevelId: "xhigh")

    @Test("saved controls use the same compatibility predicate before display and dispatch")
    func rawSavedControlsAreValidated() throws {
        let toggle = AgentGenerationReasoningChoices(efforts: nil, supportsThinking: true)
        let effort = AgentGenerationReasoningChoices(efforts: efforts, supportsThinking: false)
        let savedLow = AgentGenerationSettings(reasoningEffort: "low")
        let savedOff = AgentGenerationSettings(enableThinking: false)
        #expect(toggle.reasoningIssue(settings: savedLow) == .effort("low"))
        #expect(throws: (any Error).self) { try toggle.validate(settings: savedLow) }
        #expect(effort.reasoningIssue(settings: savedOff) == .thinking)
        #expect(throws: (any Error).self) { try effort.validate(settings: savedOff) }
        #expect(effort.reasoningIssue(settings: savedLow) == nil)
        try effort.validate(settings: savedLow)
        #expect(toggle.reasoningIssue(settings: savedOff) == nil)
        try toggle.validate(settings: savedOff)
        for choices in [toggle, effort] {
            #expect(choices.reasoningIssue(settings: .init()) == nil)
            try choices.validate(settings: .init())
        }
        // Inspecting another model must not rewrite the saved defaults or an old turn.
        #expect(savedLow.reasoningEffort == "low")
        #expect(savedOff.enableThinking == false)
    }

    @Test("an incompatible saved effort does not select Off or Default in the actual picker projection")
    func invalidThinkingSelection() throws {
        for supportsDefault in [false, true] {
            let thinking = ModelPickerThinkingControl(isEnabled: false, isExplicit: true,
                onSetEnabled: { _ in }, supportsUnspecifiedDefault: supportsDefault, selectionIsValid: false)
            let control = ModelPickerOptionsControl(capabilities: nil, thinking: thinking,
                options: [], values: [:], defaults: [:], onChange: { _, _ in },
                reasoningValidationMessage: "Choose a supported reasoning setting.")
            let snapshot = try #require(ChatPickerOptionsSnapshot.make(modelID: "toggle", control: control))
            let section = try #require(snapshot.sections.first)
            #expect(thinking.selectedMode == nil)
            #expect(section.rows.allSatisfy { !$0.selected })
            #expect(section.rows.contains { $0.action == .thinking(false) })
            #expect(section.rows.contains { $0.action == .thinking(true) })
            #expect(section.footnote == control.reasoningValidationMessage)
            #expect(supportsDefault ? section.rows.contains { $0.action == .thinking(nil) } : section.reset != nil)
        }
    }

    @Test("valid and inherited thinking selections retain their existing meanings")
    func validThinkingSelection() {
        #expect(ModelPickerThinkingControl(isEnabled: false, isExplicit: true,
            onSetEnabled: { _ in }).selectedMode == "off")
        #expect(ModelPickerThinkingControl(isEnabled: true, isExplicit: false,
            onSetEnabled: { _ in }).selectedMode == "on")
        #expect(ModelPickerThinkingControl(isEnabled: true, isExplicit: false,
            onSetEnabled: { _ in }, supportsUnspecifiedDefault: true).selectedMode == "default")
    }

    @Test("incompatible thinking does not highlight a default effort or change speculation")
    func invalidEffortSelectionPreservesMTP() throws {
        let effort = ModelOptionDefinition(id: "reasoningEffort", label: "Reasoning Effort",
            kind: .segmented([.init(id: "low", label: "Low"), .init(id: "xhigh", label: "Extra High")]))
        let mtp = ModelOptionDefinition(id: "nativeMTP", label: "MTP",
            kind: .segmented([.init(id: "auto", label: "On"), .init(id: "off", label: "Off")]))
        let control = ModelPickerOptionsControl(capabilities: efforts, options: [effort, mtp],
            values: ["nativeMTP": .string("auto")], defaults: ["reasoningEffort": .string("xhigh")],
            onChange: { _, _ in }, reasoningValidationMessage: "Choose a supported reasoning setting.")
        let snapshot = try #require(ChatPickerOptionsSnapshot.make(modelID: "effort", control: control))
        let reasoning = try #require(snapshot.sections.first { $0.id == "reasoningEffort" })
        #expect(reasoning.rows.allSatisfy { !$0.selected })
        #expect(reasoning.reset?.action == .reset(optionID: "reasoningEffort"))
        let speculation = try #require(snapshot.sections.first { $0.id == "nativeMTP" })
        #expect(speculation.rows.first { $0.selected }?.action == .segment(optionID: "nativeMTP", segmentID: "auto"))
        #expect(control.defaults["reasoningEffort"] == .string("xhigh"))
    }

    @Test("a model without reasoning controls still offers an explicit reset of incompatible saved reasoning")
    func unsupportedModelHasReset() throws {
        let control = ModelPickerOptionsControl(capabilities: nil, options: [], values: [:], defaults: [:],
            onChange: { _, _ in }, reasoningValidationMessage: "Choose a supported reasoning setting.")
        #expect(!control.isEmpty)
        let snapshot = try #require(ChatPickerOptionsSnapshot.make(modelID: "no-reasoning", control: control))
        #expect(snapshot.sections.first?.reset?.action == .reset(optionID: "reasoningEffort"))
        #expect(control.canResetOption("reasoningEffort"))
        #expect(!control.canResetOption("nativeMTP"))
        #expect(!control.canResetOption("unknown"))
        let inherited = ModelPickerOptionsControl(capabilities: nil, options: [], values: [:], defaults: [:],
            onChange: { _, _ in })
        #expect(inherited.isEmpty)
        #expect(ChatPickerOptionsSnapshot.make(modelID: "no-reasoning", control: inherited) == nil)
    }

    @Test("chat picker shows reasoning effort or thinking alongside speculative decoding without bogus default reset")
    func reasoningAndSpeculativeDecodingPickerProjection() throws {
        let mtpOption = ModelOptionDefinition(
            id: FloatingInputCard.nativeMTPOptionID,
            label: "Speculative Decoding",
            kind: .segmented([
                .init(id: "off", label: "Off (AR)"),
                .init(id: "auto", label: "On (Adaptive)"),
            ])
        )

        // 1. Boolean thinking (Ling-3.2-Air default On) + inherited Adaptive MTP -> NO reset row on either.
        let thinking = ModelPickerThinkingControl(
            isEnabled: true, isExplicit: false, onSetEnabled: { _ in })
        let inheritedControl = ModelPickerOptionsControl(
            capabilities: nil,
            thinking: thinking,
            options: [mtpOption],
            values: [:],
            defaults: [FloatingInputCard.nativeMTPOptionID: .string("auto")],
            onChange: { _, _ in }
        )
        let inheritedSnapshot = try #require(
            ChatPickerOptionsSnapshot.make(modelID: "osaurusai/Ling-3.2-Air-JANGHT2.5", control: inheritedControl))
        let thinkingSection = try #require(
            inheritedSnapshot.sections.first { $0.id == ChatPickerOptionsSnapshot.thinkingSectionID })
        #expect(thinkingSection.rows.first { $0.selected }?.action == .thinking(true))
        #expect(thinkingSection.reset == nil)
        let inheritedMTPSection = try #require(
            inheritedSnapshot.sections.first { $0.id == FloatingInputCard.nativeMTPOptionID })
        #expect(
            inheritedMTPSection.rows.first { $0.selected }?.action
                == .segment(optionID: FloatingInputCard.nativeMTPOptionID, segmentID: "auto"))
        #expect(inheritedMTPSection.reset == nil)

        // 2. Explicit per-chat override to Off (AR) -> selects Off and surfaces Reset to default.
        let overrideControl = ModelPickerOptionsControl(
            capabilities: efforts,
            thinking: nil,
            options: [efforts.reasoningOptionDefinition, mtpOption],
            values: [FloatingInputCard.nativeMTPOptionID: .string("off")],
            defaults: [
                "reasoningEffort": .string("xhigh"),
                FloatingInputCard.nativeMTPOptionID: .string("auto"),
            ],
            onChange: { _, _ in }
        )
        let overrideSnapshot = try #require(
            ChatPickerOptionsSnapshot.make(modelID: "JANGQ-AI/Qwen3.8-27B-JANG_4D", control: overrideControl))
        let effortSection = try #require(overrideSnapshot.sections.first { $0.id == "reasoningEffort" })
        #expect(
            effortSection.rows.first { $0.selected }?.action
                == .segment(optionID: "reasoningEffort", segmentID: "xhigh"))
        #expect(effortSection.reset == nil)
        let overrideMTPSection = try #require(
            overrideSnapshot.sections.first { $0.id == FloatingInputCard.nativeMTPOptionID })
        #expect(
            overrideMTPSection.rows.first { $0.selected }?.action
                == .segment(optionID: FloatingInputCard.nativeMTPOptionID, segmentID: "off"))
        #expect(overrideMTPSection.reset?.action == .reset(optionID: FloatingInputCard.nativeMTPOptionID))
    }

    @Test("option help moves behind the info icon while notices and validation stay inline")
    func helpBecomesInfoNoticeStaysFootnote() throws {
        let mtp = ModelOptionDefinition(id: "nativeMTP", label: "Speculative Decoding",
            kind: .segmented([.init(id: "off", label: "Off (AR)")]),
            help: "What it does.", notice: "Blocked for this bundle.")
        let toggle = ModelOptionDefinition(id: "sampleToggle", label: "Sample", kind: .toggle(default: false),
            help: "Toggle help.")
        let control = ModelPickerOptionsControl(capabilities: efforts,
            options: [efforts.reasoningOptionDefinition, mtp, toggle],
            values: [:], defaults: ["reasoningEffort": .string("xhigh")], onChange: { _, _ in })
        let snapshot = try #require(ChatPickerOptionsSnapshot.make(modelID: "m", control: control))

        let effort = try #require(snapshot.sections.first { $0.id == "reasoningEffort" })
        #expect(effort.info == ChatPickerOptionsSnapshot.effortInfo)
        #expect(effort.footnote == nil)
        let speculation = try #require(snapshot.sections.first { $0.id == "nativeMTP" })
        #expect(speculation.info == "What it does.")
        #expect(speculation.footnote == "Blocked for this bundle.")
        let toggleSection = try #require(snapshot.sections.first { $0.id == "sampleToggle" })
        #expect(toggleSection.footnote == nil)
        #expect(toggleSection.rows.first?.help == "Toggle help.")

        let thinkingOnly = ModelPickerOptionsControl(capabilities: nil,
            thinking: ModelPickerThinkingControl(isEnabled: true, isExplicit: false, onSetEnabled: { _ in }),
            options: [], values: [:], defaults: [:], onChange: { _, _ in },
            reasoningValidationMessage: "Choose a supported reasoning setting.")
        let thinking = try #require(ChatPickerOptionsSnapshot.make(modelID: "t", control: thinkingOnly)?.sections.first)
        #expect(thinking.info == ChatPickerOptionsSnapshot.effortInfo)
        #expect(thinking.footnote == "Choose a supported reasoning setting.")
    }
}
