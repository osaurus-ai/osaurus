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

    @Test("the inherited effort is tagged and clears the chat's choice; the footer offers Make default")
    func reasoningDefaultTagsAndFooter() throws {
        let effort = ModelOptionDefinition(id: "reasoningEffort", label: "Reasoning Effort",
            kind: .segmented([.init(id: "low", label: "Low"), .init(id: "medium", label: "Medium"),
                              .init(id: "xhigh", label: "Extra High")]))
        var saved = 0
        let save = ModelPickerReasoningDefault.Action(kind: .save, summary: "**Low** in this chat only",
            label: "Make default for Qwen", help: "Chats on Qwen start with Low.") { saved += 1 }
        let control = ModelPickerOptionsControl(capabilities: efforts, options: [effort],
            values: ["reasoningEffort": .string("low")], defaults: ["reasoningEffort": .string("medium")],
            onChange: { _, _ in },
            reasoningDefault: .init(inheritedEffort: "medium", builtInEffort: "xhigh", action: save))
        let snapshot = try #require(ChatPickerOptionsSnapshot.make(modelID: "effort", control: control))
        let reasoning = try #require(snapshot.sections.first { $0.id == "reasoningEffort" })
        let rows = Dictionary(uniqueKeysWithValues: reasoning.rows.map { ($0.label, $0) })
        #expect(rows["Low"]?.selected == true && rows["Low"]?.tag == nil)
        #expect(rows["Medium"]?.tag == .init(label: "Default", outlined: false))
        #expect(rows["Medium"]?.action == .reset(optionID: "reasoningEffort"))
        #expect(rows["Extra High"]?.tag == .init(label: "Built-in", outlined: true))
        #expect(rows["Extra High"]?.action == .segment(optionID: "reasoningEffort", segmentID: "xhigh"))
        #expect(reasoning.reset == nil)
        let footer = try #require(snapshot.footer)
        #expect(footer.summary == "**Low** in this chat only")
        #expect(footer.link.action == .reasoningDefault(.save))
        #expect(footer.link.label == "Make default for Qwen")
        #expect(footer.link.help == "Chats on Qwen start with Low.")
        #expect(snapshot.focusKeys.last == footer.link.id)
        #expect(snapshot.row(forKey: footer.link.id) == footer.link)
        control.reasoningDefault?.action?.perform()
        #expect(saved == 1)

        let restore = ModelPickerReasoningDefault.Action(kind: .restore, summary: "Using your default for this model: **Medium**",
            label: "Restore built-in (Extra High)", help: "") {}
        let inheriting = ModelPickerOptionsControl(capabilities: efforts, options: [effort],
            values: [:], defaults: ["reasoningEffort": .string("medium")], onChange: { _, _ in },
            reasoningDefault: .init(inheritedEffort: "medium", builtInEffort: "xhigh", action: restore))
        let restoreSnapshot = try #require(ChatPickerOptionsSnapshot.make(modelID: "effort", control: inheriting))
        let restoreRows = try #require(restoreSnapshot.sections.first { $0.id == "reasoningEffort" }).rows
        #expect(restoreRows.first { $0.selected }?.tag?.label == "Default")
        #expect(restoreSnapshot.footer?.link.action == .reasoningDefault(.restore))
    }

    @Test("an agent's own effort is tagged Agent, and a chat without a lasting-default step has no footer")
    func agentOwnedReasoningTag() throws {
        let effort = ModelOptionDefinition(id: "reasoningEffort", label: "Reasoning Effort",
            kind: .segmented([.init(id: "low", label: "Low"), .init(id: "xhigh", label: "Extra High")]))
        let control = ModelPickerOptionsControl(capabilities: efforts, options: [effort],
            values: [:], defaults: ["reasoningEffort": .string("low")], onChange: { _, _ in },
            reasoningDefault: .init(inheritedEffort: "low", inheritedFromAgent: true))
        let snapshot = try #require(ChatPickerOptionsSnapshot.make(modelID: "effort", control: control))
        let rows = try #require(snapshot.sections.first { $0.id == "reasoningEffort" }).rows
        #expect(rows.first { $0.id == "option:reasoningEffort:low" }?.tag == .init(label: "Agent", outlined: false))
        #expect(rows.allSatisfy { $0.tag?.outlined != true })
        #expect(snapshot.footer == nil)
    }

    @Test("boolean Thinking tags the inherited state; tri-state Thinking keeps its Default row untagged")
    func thinkingDefaultTags() throws {
        for triState in [false, true] {
            let thinking = ModelPickerThinkingControl(isEnabled: false, isExplicit: true,
                onSetEnabled: { _ in }, supportsUnspecifiedDefault: triState)
            let control = ModelPickerOptionsControl(capabilities: nil, thinking: thinking,
                options: [], values: [:], defaults: [:], onChange: { _, _ in },
                reasoningDefault: .init(inheritedThinking: true, builtInThinking: false))
            let section = try #require(ChatPickerOptionsSnapshot.make(modelID: "toggle", control: control)?.sections.first)
            if triState {
                #expect(section.rows.allSatisfy { $0.tag == nil })
            } else {
                let on = try #require(section.rows.first { $0.id == "thinking:on" })
                #expect(on.tag?.label == "Default" && on.action == .thinking(nil))
                #expect(section.rows.first { $0.id == "thinking:off" }?.tag == .init(label: "Built-in", outlined: true))
                #expect(section.reset == nil)
            }
        }
    }

    @Test("a selection that needs a choice keeps its Reset link and no tags")
    func invalidSelectionKeepsReset() throws {
        let effort = ModelOptionDefinition(id: "reasoningEffort", label: "Reasoning Effort",
            kind: .segmented([.init(id: "low", label: "Low"), .init(id: "xhigh", label: "Extra High")]))
        let control = ModelPickerOptionsControl(capabilities: efforts, options: [effort],
            values: [:], defaults: ["reasoningEffort": .string("xhigh")], onChange: { _, _ in },
            reasoningValidationMessage: "Choose a supported reasoning setting.",
            reasoningDefault: .init(inheritedEffort: "xhigh"))
        let reasoning = try #require(ChatPickerOptionsSnapshot.make(modelID: "effort", control: control)?
            .sections.first { $0.id == "reasoningEffort" })
        #expect(reasoning.rows.allSatisfy { $0.tag == nil })
        #expect(reasoning.reset?.action == .reset(optionID: "reasoningEffort"))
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
