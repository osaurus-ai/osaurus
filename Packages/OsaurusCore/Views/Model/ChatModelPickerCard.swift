import AppKit
import SwiftUI

@MainActor private enum ChatPickerLayout {
    static var rowHeight: CGFloat { ModelPickerInspectionStyle.rowHeight(ThemeManager.shared.currentTheme) }
    static var rowSpacing: CGFloat { ModelPickerInspectionStyle.metric("elements.layout.rowGap", PickerCardMetrics.rowSpacing, ThemeManager.shared.currentTheme) }
    /// Provider names are short; model ids are long and carry a price.
    static let providerColumnWidth: CGFloat = 184
    static let modelColumnWidth: CGFloat = 296
    static let optionsColumnWidth: CGFloat = 200
    /// The options column alone is wider, so the reasoning-default bar under
    /// it keeps room for "Make default for <agent>".
    static let optionsOnlyColumnWidth: CGFloat = 280
    static var columnSpacing: CGFloat { ModelPickerInspectionStyle.metric("elements.layout.columnGap", ThemeManager.shared.currentTheme.space.s20, ThemeManager.shared.currentTheme) }
    static let providerIconSize: CGFloat = 16
    /// Trailing slot of a row: the selection checkmark, or a Cloud row's
    /// favorite star while hovered.
    static let trailingSlotWidth: CGFloat = 16
    static var padding: CGFloat { ModelPickerInspectionStyle.metric("padding", PickerCardMetrics.padding, ThemeManager.shared.currentTheme) }
    /// Vertical gap between option sections in the third column.
    static var sectionSpacing: CGFloat { ModelPickerInspectionStyle.metric("elements.layout.sectionGap", PickerCardMetrics.sectionSpacing, ThemeManager.shared.currentTheme) }
    /// Height of a section sub-heading (e.g. "Reasoning Effort") in the
    /// options column, including its bottom gap.
    static let sectionTitleHeight = PickerCardMetrics.sectionTitleHeight
    /// Estimated height of a help footnote under a section.
    static let sectionFootnoteHeight: CGFloat = 44
    /// Height of the quiet "Reset to default" link row.
    static let resetLinkHeight: CGFloat = 32
    /// Height of the reasoning-default bar under the columns, divider included.
    static let footerHeight: CGFloat = 40
}

/// Presentation-only projection of the selected model's `ModelPickerOptionsControl`
/// into the picker's third column. Only presentation values survive while the
/// outgoing column is clipped away; actions always resolve against the
/// currently selected model's live control.
struct ChatPickerOptionsSnapshot: Equatable {
    enum Action: Equatable {
        /// Semantic Thinking: `nil` clears the override (model default).
        case thinking(Bool?)
        case segment(optionID: String, segmentID: String)
        case toggle(optionID: String)
        case reset(optionID: String)
        /// The control's lasting-default action (make default / restore built-in).
        case reasoningDefault(ModelPickerReasoningDefault.Kind)
    }

    /// Capsule after a row's label naming where its value comes from.
    struct Tag: Equatable {
        let label: String
        /// Outlined for a value that is not in effect (the replaced built-in).
        let outlined: Bool
    }

    struct Row: Identifiable, Equatable {
        /// Doubles as the focus key.
        let id: String
        let label: String
        let help: String
        let selected: Bool
        let action: Action
        var tag: Tag? = nil
    }

    /// Full-width bar under the columns: the chat's reasoning state in words,
    /// and the one action that keeps or drops a lasting default.
    struct Footer: Equatable {
        let summary: String
        let link: Row
    }

    struct Section: Identifiable, Equatable {
        let id: String
        /// Sub-heading above the rows; nil for a single self-labelled row
        /// (toggle options) where a heading would only repeat the label.
        let title: String?
        let rows: [Row]
        /// What the section's feature does; shown behind an info icon.
        var info: String? = nil
        /// State the user must see without hovering (validation, blocked).
        let footnote: String?
        /// Quiet "Reset to default" link shown when the user has an explicit
        /// value and the section has no dedicated Default row.
        let reset: Row?
    }

    let modelID: String?
    let sections: [Section]
    var footer: Footer? = nil

    var focusKeys: [String] {
        sections.flatMap { section in section.rows.map(\.id) + (section.reset.map { [$0.id] } ?? []) }
            + (footer.map { [$0.link.id] } ?? [])
    }

    func row(forKey key: String) -> Row? {
        for section in sections {
            if let row = section.rows.first(where: { $0.id == key }) { return row }
            if let reset = section.reset, reset.id == key { return reset }
        }
        if let link = footer?.link, link.id == key { return link }
        return nil
    }

    static let thinkingSectionID = "thinking"
    private static let effortSectionIDs = ["reasoningEffort", "reasoning-unsupported", thinkingSectionID]

    static var effortInfo: String {
        LCached("How much the model thinks before it answers. Higher effort helps with harder questions but takes longer and uses more tokens.")
    }

    /// The section that says how hard the model thinks: its effort levels,
    /// else its Thinking on/off row.
    var effortSectionID: String? { Self.effortSectionID(in: sections) }

    private static func effortSectionID(in sections: [Section]) -> String? {
        effortSectionIDs.first { id in sections.contains { $0.id == id } }
    }

    static func make(modelID: String?, control: ModelPickerOptionsControl?) -> ChatPickerOptionsSnapshot? {
        guard let control, !control.isEmpty else { return nil }
        var sections: [Section] = []

        if let thinking = control.thinking {
            var rows: [Row] = []
            let selectedID = thinking.selectedMode
            if thinking.supportsUnspecifiedDefault {
                rows.append(
                    Row(
                        id: "thinking:default",
                        label: LCached("Default"),
                        help: LCached("Use the model's own thinking default"),
                        selected: selectedID == "default",
                        action: .thinking(nil)
                    )
                )
            }
            rows.append(
                Row(
                    id: "thinking:on",
                    label: LCached("On"),
                    help: LCached("Let the model reason before it answers"),
                    selected: selectedID == "on",
                    action: .thinking(true)
                )
            )
            rows.append(
                Row(
                    id: "thinking:off",
                    label: LCached("Off"),
                    help: LCached("Answer directly without a reasoning pass"),
                    selected: selectedID == "off",
                    action: .thinking(false)
                )
            )
            // On/Off is the coarsest reasoning effort; keep "Thinking" only
            // when a real effort option sits beside it, so titles stay unique.
            let hasEffortOption = control.options.contains { $0.id == "reasoningEffort" }
            sections.append(
                Section(
                    id: thinkingSectionID,
                    title: hasEffortOption ? LCached("thinking.mode.label") : LCached("Reasoning Effort"),
                    rows: rows,
                    footnote: control.reasoningValidationMessage,
                    reset: thinking.isExplicit && !thinking.supportsUnspecifiedDefault
                        ? Row(
                            id: "reset:thinking",
                            label: LCached("Reset to default"),
                            help: LCached("Reset to default"),
                            selected: false,
                            action: .thinking(nil)
                        )
                        : nil
                )
            )
        }

        for option in control.options {
            let isExplicit = control.values[option.id] != nil
                || (option.id == "reasoningEffort" && control.reasoningValidationMessage != nil)
            let resetRow =
                isExplicit
                ? Row(
                    id: "reset:\(option.id)",
                    label: LCached("Reset to default"),
                    help: LCached("Reset to default"),
                    selected: false,
                    action: .reset(optionID: option.id)
                )
                : nil
            switch option.kind {
            case .segmented(let segments):
                let selectedID = control.effectiveSegmentId(for: option)
                let hasDefaultSegment = segments.contains { $0.id == ModelOptionSegment.defaultID }
                let rows = segments.map { segment in
                    Row(
                        id: "option:\(option.id):\(segment.id)",
                        label: segment.label,
                        help: option.id == "reasoningEffort"
                            ? control.capabilities?.levels.first { $0.id == segment.id }?.description ?? segment.label
                            : segment.label,
                        selected: selectedID == segment.id,
                        action: .segment(optionID: option.id, segmentID: segment.id)
                    )
                }
                sections.append(
                    Section(id: option.id, title: option.label, rows: rows,
                            info: option.help,
                            footnote: option.id == "reasoningEffort" && control.thinking == nil
                                ? control.reasoningValidationMessage ?? option.notice : option.notice,
                            reset: hasDefaultSegment ? nil : resetRow)
                )
            case .toggle:
                let isOn = control.effectiveToggleValue(for: option)
                sections.append(
                    Section(
                        id: option.id,
                        title: nil,
                        rows: [
                            Row(
                                id: "option:\(option.id)",
                                label: option.label,
                                help: option.help ?? option.label,
                                selected: isOn,
                                action: .toggle(optionID: option.id)
                            )
                        ],
                        info: option.help,
                        footnote: option.notice,
                        reset: resetRow
                    )
                )
            }
        }

        if let message = control.reasoningValidationMessage,
            control.thinking == nil,
            !control.options.contains(where: { $0.id == "reasoningEffort" })
        {
            sections.insert(Section(id: "reasoning-unsupported", title: LCached("Reasoning Effort"),
                rows: [], footnote: message,
                reset: Row(id: "reset:reasoningEffort", label: LCached("Reset to default"),
                    help: LCached("Reset to default"), selected: false, action: .reset(optionID: "reasoningEffort"))), at: 0)
        }

        guard !sections.isEmpty else { return nil }
        let effortID = effortSectionID(in: sections)
        if let index = sections.firstIndex(where: { $0.id == effortID }), sections[index].info == nil {
            sections[index].info = effortInfo
        }
        guard let reasoning = control.reasoningDefault else {
            return ChatPickerOptionsSnapshot(modelID: modelID, sections: sections)
        }
        if control.reasoningValidationMessage == nil {
            sections = sections.map { tagInheritedRows($0, reasoning) }
        }
        let footer = reasoning.action.map { action in
            Footer(
                summary: action.summary,
                link: Row(
                    id: "reasoning-default:\(action.kind == .save ? "save" : "restore")",
                    label: action.label,
                    help: action.help,
                    selected: false,
                    action: .reasoningDefault(action.kind)
                )
            )
        }
        return ChatPickerOptionsSnapshot(modelID: modelID, sections: sections, footer: footer)
    }

    /// Tags the row a chat gets without its own choice ("Default", or "Agent"
    /// for the agent's own reasoning) and, while a saved default replaces it,
    /// the model's built-in one. Choosing the default row clears the chat's
    /// choice, so the section needs no Reset link.
    private static func tagInheritedRows(_ section: Section, _ reasoning: ModelPickerReasoningDefault) -> Section {
        let inheritedID: String?
        let builtInID: String?
        let clear: Action
        if section.id == "reasoningEffort" {
            inheritedID = reasoning.inheritedEffort.map { "option:reasoningEffort:\($0)" }
            builtInID = reasoning.builtInEffort.map { "option:reasoningEffort:\($0)" }
            clear = .reset(optionID: "reasoningEffort")
        } else if section.id == thinkingSectionID, !section.rows.contains(where: { $0.id == "thinking:default" }) {
            inheritedID = reasoning.inheritedThinking.map { $0 ? "thinking:on" : "thinking:off" }
            builtInID = reasoning.builtInThinking.map { $0 ? "thinking:on" : "thinking:off" }
            clear = .thinking(nil)
        } else {
            return section
        }
        guard let inheritedID, section.rows.contains(where: { $0.id == inheritedID }) else { return section }
        let rows = section.rows.map { row in
            if row.id == inheritedID {
                return Row(id: row.id, label: row.label, help: row.help, selected: row.selected, action: clear,
                           tag: Tag(label: reasoning.inheritedFromAgent ? LCached("Agent") : LCached("Default"), outlined: false))
            }
            guard row.id == builtInID else { return row }
            var builtIn = row
            builtIn.tag = Tag(label: LCached("Built-in"), outlined: true)
            return builtIn
        }
        return Section(id: section.id, title: section.title, rows: rows, info: section.info,
                       footnote: section.footnote, reset: nil)
    }

    /// Estimated rendered height of the column body (below the column
    /// heading), for the card frame.
    @MainActor var estimatedHeight: CGFloat {
        var total: CGFloat = 0
        for (index, section) in sections.enumerated() {
            if index > 0 { total += ChatPickerLayout.sectionSpacing }
            if section.title != nil { total += ChatPickerLayout.sectionTitleHeight }
            total += CGFloat(section.rows.count) * ChatPickerLayout.rowHeight
                + CGFloat(max(0, section.rows.count - 1)) * ChatPickerLayout.rowSpacing
            if section.footnote != nil { total += ChatPickerLayout.sectionFootnoteHeight }
            if section.reset != nil { total += ChatPickerLayout.resetLinkHeight }
        }
        return total
    }
}

/// The chat-only, column-based picker. Selection and option persistence remain
/// owned by FloatingInputCard; browsing another provider never changes a model.
///
/// Every option the selected model exposes (Thinking, reasoning level,
/// speculative depth, profile toggles) renders in one consistent third column
/// using the same rows as Provider and Model, so there is no separate options
/// page.
struct ChatModelPickerCard: View {
    let providers: [ChatModelPickerProvider]
    @Binding var selectedModel: String?
    let optionsControl: ModelPickerOptionsControl?
    /// The harness row the agent runs on; nil on the built-in loop, where
    /// `selectedModel` is the live choice.
    var selectedHarnessID: String? = nil
    /// Options for the selected harness row (Claude Code's effort). Shown in
    /// place of `optionsControl`, which belongs to the built-in model.
    var harnessOptionsControl: ModelPickerOptionsControl? = nil
    /// While a turn runs, rows that would move the agent to another runtime
    /// are disabled; the running turn keeps its process.
    var runtimeSwitchLocked = false
    /// A harness row was picked, or nil when a model row moves the agent
    /// back to the built-in loop.
    var onSelectHarness: (ChatHarnessPickerOption?) -> Void = { _ in }
    let onExploreLocal: () -> Void
    let onExploreCloud: () -> Void
    let onSizeChange: (CGSize) -> Void
    /// Only the options column: no provider or model list. Built through
    /// `modelOptions(model:optionsControl:onSizeChange:)`.
    private(set) var optionsOnly = false

    /// The model's option sections alone, for a chat that must not change its
    /// model (an agent locked to it). There is no model row to pick, and the
    /// selection is a constant, so nothing here can move the chat off `model`.
    static func modelOptions(
        model: String,
        optionsControl: ModelPickerOptionsControl?,
        onSizeChange: @escaping (CGSize) -> Void
    ) -> ChatModelPickerCard {
        var card = ChatModelPickerCard(
            providers: [],
            selectedModel: .constant(model),
            optionsControl: optionsControl,
            onExploreLocal: {},
            onExploreCloud: {},
            onSizeChange: onSizeChange
        )
        card.optionsOnly = true
        return card
    }

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var inspectorEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.anchoredCardMetrics) private var cardMetrics
    @State private var browsedProviderID: String?
    @State private var search = ""
    @ObservedObject var favorites = FavoriteModelsStore.shared
    @FocusState private var focus: String?
    @State private var keyboardNavigation = false
    @State private var retainedOptions: ChatPickerOptionsSnapshot?
    @State private var visibleOptionsWidth: CGFloat = 0

    private var provider: ChatModelPickerProvider? {
        providers.first { $0.id == browsedProviderID }
            ?? Self.selectedProvider(in: providers, selectedModel: selectedModel, selectedHarnessID: selectedHarnessID)
            ?? providers.first { $0.isActive }
    }

    private static func selectedProvider(
        in providers: [ChatModelPickerProvider],
        selectedModel: String?,
        selectedHarnessID: String?
    ) -> ChatModelPickerProvider? {
        if let selectedHarnessID {
            return providers.first { $0.harnessOptions.contains { $0.id == selectedHarnessID } }
        }
        return providers.first { $0.models.contains { $0.id == selectedModel } }
    }

    private var harnessOptions: [ChatHarnessPickerOption] {
        provider?.harnessOptions ?? []
    }

    /// A model row is the live choice only on the built-in loop.
    private var builtInSelectedModel: String? {
        selectedHarnessID == nil ? selectedModel : nil
    }

    private var models: [ModelPickerItem] {
        guard let provider else { return [] }
        return provider.models.filter {
            search.isEmpty || $0.displayName.localizedStandardContains(search)
                || $0.id.localizedStandardContains(search)
        }
    }

    private var control: ModelPickerOptionsControl? {
        if optionsOnly { return optionsControl }
        return Self.visibleControl(
            provider: provider,
            selectedModel: selectedModel,
            selectedHarnessID: selectedHarnessID,
            optionsControl: optionsControl,
            harnessOptionsControl: harnessOptionsControl
        )
    }

    /// Options show only beside the live choice: the harness row the agent
    /// runs on, or the built-in model when it runs on none.
    private static func visibleControl(
        provider: ChatModelPickerProvider?,
        selectedModel: String?,
        selectedHarnessID: String?,
        optionsControl: ModelPickerOptionsControl?,
        harnessOptionsControl: ModelPickerOptionsControl?
    ) -> ModelPickerOptionsControl? {
        if let selectedHarnessID {
            guard provider?.harnessOptions.contains(where: { $0.id == selectedHarnessID }) == true else { return nil }
            return harnessOptionsControl
        }
        guard provider?.models.contains(where: { $0.id == selectedModel }) == true else { return nil }
        return optionsControl
    }

    /// The row the options column belongs to, so a retained snapshot can't
    /// write into a different row's options.
    private var optionsOwnerID: String? {
        selectedHarnessID ?? selectedModel
    }

    /// Shrinks all three columns together when the window is too narrow.
    private var columnScale: CGFloat {
        guard let availableWidth = cardMetrics?.availableSize.width else { return 1 }
        let threeColumnChrome = 2 * ChatPickerLayout.padding + 2 * ChatPickerLayout.columnSpacing
        let fullColumnsWidth = ChatPickerLayout.providerColumnWidth + ChatPickerLayout.modelColumnWidth
            + ChatPickerLayout.optionsColumnWidth
        return min(1, max(0, availableWidth - threeColumnChrome) / fullColumnsWidth)
    }

    private var providerColumnWidth: CGFloat { max(1, ChatPickerLayout.providerColumnWidth * columnScale) }
    private var modelColumnWidth: CGFloat { max(1, ChatPickerLayout.modelColumnWidth * columnScale) }
    private var optionsColumnWidth: CGFloat { max(1, ChatPickerLayout.optionsColumnWidth * columnScale) }

    private var twoColumnWidth: CGFloat {
        Self.twoColumnWidth(scale: columnScale)
    }

    private static func twoColumnWidth(scale: CGFloat) -> CGFloat {
        (ChatPickerLayout.providerColumnWidth + ChatPickerLayout.modelColumnWidth) * scale
            + ChatPickerLayout.columnSpacing + 2 * ChatPickerLayout.padding
    }

    private var optionsAreRevealed: Bool { isRevealed(currentOptions) }

    private func isRevealed(_ options: ChatPickerOptionsSnapshot?) -> Bool {
        options != nil
            && (optionsOnly || visibleOptionsWidth >= optionsColumnWidth + ChatPickerLayout.columnSpacing - 0.5)
    }

    private var currentOptions: ChatPickerOptionsSnapshot? {
        ChatPickerOptionsSnapshot.make(modelID: optionsOwnerID, control: control)
    }

    static func initialSize(
        providers: [ChatModelPickerProvider],
        selectedModel: String?,
        optionsControl: ModelPickerOptionsControl?,
        selectedHarnessID: String? = nil,
        harnessOptionsControl: ModelPickerOptionsControl? = nil
    ) -> CGSize {
        let provider = selectedProvider(in: providers, selectedModel: selectedModel, selectedHarnessID: selectedHarnessID)
            ?? providers.first { $0.isActive }
        let control = visibleControl(
            provider: provider,
            selectedModel: selectedModel,
            selectedHarnessID: selectedHarnessID,
            optionsControl: optionsControl,
            harnessOptionsControl: harnessOptionsControl
        )
        return cardSize(provider: provider, providerCount: providers.count,
                        options: ChatPickerOptionsSnapshot.make(modelID: selectedHarnessID ?? selectedModel, control: control),
                        scale: 1)
    }

    /// Size of the options-only card (`modelOptions`) before it measures itself.
    static func modelOptionsSize(model: String, optionsControl: ModelPickerOptionsControl?) -> CGSize {
        optionsOnlySize(ChatPickerOptionsSnapshot.make(modelID: model, control: optionsControl))
    }

    private static func optionsOnlySize(_ options: ChatPickerOptionsSnapshot?) -> CGSize {
        let footerHeight = options?.footer == nil ? 0 : ChatPickerLayout.footerHeight
        return CGSize(width: ChatPickerLayout.optionsOnlyColumnWidth + 2 * ChatPickerLayout.padding,
                      height: min(480, 68 + (options?.estimatedHeight ?? 0)) + footerHeight)
    }

    private func preferredSize(options: ChatPickerOptionsSnapshot?) -> CGSize {
        if optionsOnly { return Self.optionsOnlySize(options) }
        return Self.cardSize(provider: provider, providerCount: providers.count, options: options, scale: columnScale)
    }

    private static func cardSize(
        provider: ChatModelPickerProvider?,
        providerCount: Int,
        options: ChatPickerOptionsSnapshot?,
        scale: CGFloat
    ) -> CGSize {
        let twoColumnWidth = twoColumnWidth(scale: scale)
        let optionsColumnWidth = max(1, ChatPickerLayout.optionsColumnWidth * scale)
        let count = min(8, max(providerCount, provider?.rowCount ?? 0))
        let modelFooter = provider?.isLocal == true || provider?.isOsaurusCloud == true ? 44 : 0
        let searchHeight = (provider?.models.count ?? 0) > 10 ? 38 : 0
        let rowsHeight = CGFloat(count) * ChatPickerLayout.rowHeight
            + CGFloat(max(0, count - 1)) * ChatPickerLayout.rowSpacing
        let groupTitles = CGFloat(provider?.groupTitleCount ?? 0) * PickerCardMetrics.sectionTitleHeight
        let listHeight = rowsHeight + groupTitles + CGFloat(modelFooter + searchHeight)
        let optionsHeight = options?.estimatedHeight ?? 0
        let footerHeight = options?.footer == nil ? 0 : ChatPickerLayout.footerHeight
        return CGSize(width: twoColumnWidth + (options == nil ? 0 : optionsColumnWidth + ChatPickerLayout.columnSpacing),
                      height: min(480, max(236, 68 + max(listHeight, optionsHeight))) + footerHeight)
    }

    var body: some View {
        // Built once per pass: every consumer below reads these values.
        let options = currentOptions
        let size = preferredSize(options: options)
        let revealed = isRevealed(options)
        return content(options: options, revealed: revealed)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .pickerCardSurface(assignmentFamily: 26)
            // The card is hosted in its own panel, outside the window's environment.
            .settingsLandingEnvironment()
            .contentShape(Rectangle())
            .onAppear {
                keyboardNavigation = NSApp.currentEvent?.type == .keyDown
                reportSize(size)
                if optionsOnly {
                    focus = options?.focusKeys.first
                } else {
                    focus = provider.map { "provider:\($0.id)" } ?? providers.first.map { "provider:\($0.id)" }
                }
            }
            .onChange(of: size) { _, size in reportSize(size) }
            .onChange(of: options, initial: true) { previous, current in
                if let current {
                    retainedOptions = current
                } else {
                    retainedOptions = visibleOptionsWidth > 0 ? previous ?? retainedOptions : nil
                }
                restoreOptionsFocusIfNeeded(current)
            }
            .onChange(of: revealed) { _, revealed in
                if !revealed { restoreOptionsFocusIfNeeded(nil) }
            }
            .onChange(of: providers) { _, updated in
                if !updated.contains(where: { $0.id == browsedProviderID && $0.isActive }) {
                    browsedProviderID = nil
                }
            }
            .onKeyPress(phases: .down) { _ in
                keyboardNavigation = true
                return .ignored
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                guard press.isUnmodified, focus != "search" else { return .ignored }
                keyboardNavigation = true
                switch press.key {
                case .upArrow: moveFocus(.up)
                case .downArrow: moveFocus(.down)
                case .leftArrow: moveFocus(.left)
                default: moveFocus(.right)
                }
                return .handled
            }
            .accessibilityIdentifier(optionsOnly ? "chat-model-options" : "chat-model-picker")
    }

    private func content(options: ChatPickerOptionsSnapshot?, revealed: Bool) -> some View {
        VStack(spacing: theme.space.s0) {
            if optionsOnly {
                optionsOnlyColumn(options: options)
            } else {
                columns(options: options, revealed: revealed)
            }
            if let snapshot = options, let footer = snapshot.footer {
                reasoningFooter(footer, in: snapshot)
            }
        }
    }

    private func columns(options: ChatPickerOptionsSnapshot?, revealed: Bool) -> some View {
        GeometryReader { geometry in
            let slotWidth = min(optionsColumnWidth + ChatPickerLayout.columnSpacing,
                                max(0, geometry.size.width - twoColumnWidth))
            HStack(alignment: .top, spacing: theme.space.s0) {
                providerColumn.frame(width: providerColumnWidth)
                Color.clear.frame(width: ChatPickerLayout.columnSpacing).nativeCatalogTarget(["component.library.26.elements.layout.columnGap"], "Between picker columns").accessibilityHidden(true)
                modelColumn.frame(width: modelColumnWidth)
                optionsSlot(width: slotWidth, options: options, revealed: revealed)
            }
            .padding(ChatPickerLayout.padding)
            .nativeCatalogTarget(["component.library.26.elements.container.padding"], "Picker inner padding")
            .onChange(of: slotWidth, initial: true) { _, width in
                visibleOptionsWidth = width
                if width == 0, options == nil { retainedOptions = nil }
            }
        }
    }

    private func optionsOnlyColumn(options: ChatPickerOptionsSnapshot?) -> some View {
        Group {
            if let snapshot = options {
                optionsColumn(snapshot)
            } else {
                Color.clear.accessibilityHidden(true)
            }
        }
        .frame(width: ChatPickerLayout.optionsOnlyColumnWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(ChatPickerLayout.padding)
        .nativeCatalogTarget(["component.library.26.elements.container.padding"], "Picker inner padding")
    }

    private func optionsSlot(width: CGFloat, options: ChatPickerOptionsSnapshot?, revealed: Bool) -> some View {
        HStack(alignment: .top, spacing: theme.space.s0) {
            Color.clear.frame(width: ChatPickerLayout.columnSpacing).nativeCatalogTarget(["component.library.26.elements.layout.columnGap"], "Between picker columns").accessibilityHidden(true)
            Group {
                if let snapshot = options ?? retainedOptions {
                    optionsColumn(snapshot)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }
            .frame(width: optionsColumnWidth)
        }
        .frame(width: optionsColumnWidth + ChatPickerLayout.columnSpacing, alignment: .leading)
        .frame(width: width, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
        .disabled(!revealed)
        .allowsHitTesting(revealed)
        .accessibilityHidden(!revealed)
    }

    private static func isOptionsFocusKey(_ key: String) -> Bool {
        key.hasPrefix("thinking:") || key.hasPrefix("option:") || key.hasPrefix("reset:")
            || key.hasPrefix("reasoning-default:")
    }

    private func restoreOptionsFocusIfNeeded(_ snapshot: ChatPickerOptionsSnapshot?) {
        guard let focus, Self.isOptionsFocusKey(focus) else { return }
        guard snapshot?.row(forKey: focus) == nil else { return }
        if optionsOnly {
            self.focus = snapshot?.focusKeys.first
        } else if let selectedHarnessID, harnessOptions.contains(where: { $0.id == selectedHarnessID }) {
            self.focus = selectedHarnessID
        } else if let selectedModel, models.contains(where: { $0.id == selectedModel }) {
            self.focus = "model:\(selectedModel)"
        } else {
            self.focus = models.first.map { "model:\($0.id)" } ?? provider.map { "provider:\($0.id)" }
        }
    }

    private func reportSize(_ size: CGSize) {
        DispatchQueue.main.async { onSizeChange(size) }
    }

    private func heading(_ title: String, info: String? = nil, lessonAnchor anchor: String? = nil,
                         showsPriceUnit: Bool = false) -> some View {
        PickerCardHeading(title: title, assignmentFamily: 26, info: info) {
            if showsPriceUnit {
                // Ends where the row prices end: row inset, trailing slot, gap.
                Text(verbatim: LCached("In / out, credits per 1M"))
                    .modelPickerTextStyle(.footnote, property: "elements.row.caption")
                    .modelPickerInk("secondary", fallback: theme.text.tertiary)
                    .lineLimit(1)
                    .padding(.trailing, theme.space.s12 + ChatPickerLayout.trailingSlotWidth + theme.space.s8)
                    .help(LCached("Prices are in credits per million tokens, input then output. 10,000 credits = $1."))
                    .accessibilityIdentifier("chat-model-picker-price-unit")
            }
        }
            .lessonAnchor(anchor, radius: theme.radius.small)
            .padding(.bottom, ModelPickerInspectionStyle.metric("elements.layout.headingGap", theme.space.s8, theme))
            .nativeCatalogTarget(["component.library.26.elements.heading.heading", "component.library.26.elements.body.foreground", "component.library.26.elements.layout.headingGap"], "\(title) heading → content")
    }

    private var providerColumn: some View {
        VStack(alignment: .leading, spacing: theme.space.s0) {
            heading(L("Provider"), lessonAnchor: "lessons.modelPicker.provider")
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: ChatPickerLayout.rowSpacing) {
                        ForEach(providers) { item in
                            let key = "provider:\(item.id)"
                            let title = item.isLocal ? L("Local") : item.title
                            ChatPickerRow(
                                title: title,
                                selected: item.id == provider?.id,
                                muted: !item.isActive,
                                explore: !item.isActive,
                                focused: keyboardNavigation && focus == key,
                                icon: { providerIcon(item) },
                                action: { chooseProvider(item) }
                            )
                            .focused($focus, equals: key)
                            .id(key)
                            .accessibilityLabel(item.isActive ? title : "\(L("Explore")) \(title)")
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .onChange(of: focus) { _, key in
                    if let key, key.hasPrefix("provider:") { proxy.scrollTo(key) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private struct ModelListIdentity: Hashable {
        let providerID: String?
        let search: String
    }

    private var modelColumn: some View {
        // Resolved once per pass; each row would otherwise rescan providers.
        let provider = self.provider
        let models = self.models
        let isCloud = provider?.isOsaurusCloud == true
        return VStack(alignment: .leading, spacing: theme.space.s0) {
            heading(L("Model"), lessonAnchor: "lessons.modelPicker.model",
                    showsPriceUnit: provider?.showsPrices == true)
            if (provider?.models.count ?? 0) > 10 {
                SearchField(text: $search, placeholder: "Find a model", fillsAvailableWidth: true,
                    onFocusChange: { focused in
                        if focused { focus = "search" }
                        else if focus == "search" { focus = nil }
                    }, onMove: { delta in
                        let results = harnessOptions.map(\.id) + models.map { "model:\($0.id)" }
                        guard let target = delta > 0 ? results.first : results.last else { return }
                        keyboardNavigation = true
                        focus = target
                    })
                    .nativeCatalogTarget(["background", "border", "foreground", "placeholder", "text", "radius", "paddingX", "paddingY", "borderWidth"].map { "component.library.26.elements.input." + $0 }, "Model search field")
                    .padding(.bottom, ModelPickerInspectionStyle.metric("elements.layout.searchResultsGap", theme.space.s8, theme))
                    .nativeCatalogTarget(["component.library.26.elements.layout.searchResultsGap"], "Search field → results")
                    .accessibilityLabel(L("Find a model"))
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: ChatPickerLayout.rowSpacing) {
                        if provider?.needsSignIn == true {
                            Text(L("Not signed in"))
                                .modelPickerTextStyle(.bodySmall, property: "text")
                                .modelPickerInk("secondary", fallback: theme.text.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .help(L("Picking a model asks you to sign in to Claude Code first."))
                                .accessibilityIdentifier("chat-model-picker-not-signed-in")
                        }
                        ForEach(harnessOptions) { option in
                            let selected = option.id == selectedHarnessID
                            let locked = runtimeSwitchLocked && !selected
                            ChatPickerRow(title: option.title, selected: selected, muted: locked,
                                          focused: keyboardNavigation && focus == option.id, icon: { EmptyView() }) {
                                guard !locked, !selected else { return }
                                onSelectHarness(option)
                            }
                            .disabled(locked)
                            .focused($focus, equals: option.id)
                            .id(option.id)
                            .help(locked ? L("Wait for the current reply to finish before switching runtimes.") : option.title)
                        }
                        let encryptedIDs = provider?.encryptedModelIDs ?? []
                        let encrypted = models.filter { encryptedIDs.contains($0.id) }
                        let others = models.filter { !encryptedIDs.contains($0.id) }
                        if !encrypted.isEmpty {
                            encryptedGroupTitle
                            ForEach(encrypted) { modelRow($0, encrypted: true, isCloud: isCloud) }
                            if !others.isEmpty {
                                otherGroupTitle
                            }
                        }
                        ForEach(others) { modelRow($0, encrypted: false, isCloud: isCloud) }
                        if models.isEmpty && harnessOptions.isEmpty {
                            Text(
                                search.isEmpty
                                    ? L("Choose a provider to browse models.")
                                    : L("No matching models. Try another name.")
                            )
                            .modelPickerTextStyle(.bodySmall, property: "text")
                            .modelPickerInk("secondary", fallback: theme.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, theme.space.s12)
                        }
                        if let provider, provider.isLocal || provider.isOsaurusCloud {
                            footerButton(L("More models"), key: "more", icon: "arrow.forward") {
                                provider.isLocal ? onExploreLocal() : onExploreCloud()
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel(provider.isLocal ? L("More local models") : L("More Osaurus Cloud models"))
                            .id("more")
                        }
                    }
                }
                // Filtering can remove the selected row far below the first match.
                // Reset the scroll container so LazyVStack cannot retain an offset
                // beyond the new result set and display an empty model column.
                .id(ModelListIdentity(providerID: provider?.id, search: search))
                .onAppear {
                    if search.isEmpty, let selectedModel,
                        models.contains(where: { $0.id == selectedModel }) {
                        proxy.scrollTo("model:\(selectedModel)", anchor: .center)
                    }
                }
                .onChange(of: focus) { _, key in
                    if let key {
                        if key.hasPrefix("model:") || key.hasPrefix("harness:") || key == "more" { proxy.scrollTo(key) }
                        if key.hasPrefix("favorite:") { proxy.scrollTo("model:" + key.dropFirst(9)) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// "Encrypted" heading over the encrypted models, with the explainer.
    private var encryptedGroupTitle: some View {
        PickerCardSectionTitle(
            title: EncryptedChatCopy.badge, assignmentFamily: 26,
            titleAccessory: AnyView(
                PickerGroupInfoButton(label: EncryptedChatCopy.title, hint: EncryptedChatCopy.body) {
                    EncryptedChatExplainerCard()
                }),
            leadingIcon: AnyView(
                Image(systemName: "lock.fill")
                    .glyphSize(.footnote, weight: .semibold)
                    .foregroundStyle(theme.status.success.ink ?? theme.status.success.foreground)
                    .accessibilityHidden(true))
        ) { EmptyView() }
        .accessibilityIdentifier("chat-model-picker-encrypted-group")
    }

    /// "Other models" heading under the encrypted ones, saying who can read them.
    private var otherGroupTitle: some View {
        PickerCardSectionTitle(
            title: L("Other models"), assignmentFamily: 26,
            titleAccessory: AnyView(
                PickerGroupInfoButton(label: EncryptedChatCopy.standardTitle, hint: EncryptedChatCopy.standardBody) {
                    StandardCloudExplainerCard()
                })
        ) { EmptyView() }
        .accessibilityIdentifier("chat-model-picker-other-group")
    }

    private func modelRow(_ model: ModelPickerItem, encrypted: Bool, isCloud: Bool) -> some View {
        let key = "model:\(model.id)"
        let favoriteKey = "favorite:\(model.id)"
        let locked = runtimeSwitchLocked && selectedHarnessID != nil
        let price = isCloud ? model.tokenPriceSummary : nil
        let help = [model.displayName, encrypted ? EncryptedChatCopy.badge : nil, model.tokenPriceHelp]
            .compactMap { $0 }.joined(separator: "\n")
        return RowHoverAccessory(
            enabled: isCloud,
            pinned: keyboardNavigation && (focus == key || focus == favoriteKey)
        ) { revealed in
            ChatPickerRow(title: model.displayName, detail: price, selected: model.id == builtInSelectedModel,
                          muted: locked, focused: keyboardNavigation && focus == key,
                          icon: { EmptyView() },
                          reservesTrailingSlot: isCloud, hoverOverride: revealed, help: help) {
                guard !locked else { return }
                if selectedHarnessID != nil { onSelectHarness(nil) }
                selectedModel = model.id
            }
            .disabled(locked)
            .focused($focus, equals: key)
        } accessory: {
            favoriteButton(model, key: favoriteKey)
        }
        .id(key)
        .accessibilityValue(encrypted ? EncryptedChatCopy.badge : "")
    }

    /// Every Cloud row here is a favorite (or the current model), so the star
    /// only appears on hover or keyboard focus, as the way to remove it.
    private func favoriteButton(_ model: ModelPickerItem, key: String) -> some View {
        let saved = favorites.isFavorite(model.favoriteKey)
        let label = saved ? LCached("Remove from favorites") : LCached("Add to favorites")
        return Button {
            favorites.toggle(model.favoriteKey)
        } label: {
            Image(systemName: saved ? "star.fill" : "star")
                .glyphSize(.footnote)
                .modelPickerInk("secondary", fallback: theme.text.secondary)
                .frame(width: ChatPickerLayout.trailingSlotWidth, height: ChatPickerLayout.trailingSlotWidth)
                .contentShape(Rectangle())
        }
        .assignedBasePlainButtonStyle()
        .focusable()
        .focusEffectDisabled()
        .focused($focus, equals: key)
        .overlay(alignment: .bottom) {
            if keyboardNavigation && focus == key {
                Rectangle().fill(theme.text.secondary).frame(height: 1).offset(y: theme.space.s2)
            }
        }
        .onKeyPress(keys: [.return, .space]) { key in
            guard inspectorEnabled, key.isUnmodified else { return .ignored }
            if key.phase == .down { favorites.toggle(model.favoriteKey) }
            return .handled
        }
        // Lines the star up with the row's trailing checkmark slot.
        .padding(.trailing, theme.space.s12)
        .accessibilityLabel("\(label): \(model.displayName)")
        .help(label)
    }

    private func optionsColumn(_ snapshot: ChatPickerOptionsSnapshot) -> some View {
        // A lone titled section names the column itself instead of nesting
        // under a generic heading.
        let promotedTitle = snapshot.sections.count == 1 ? snapshot.sections.first?.title : nil
        let effortIsPromoted = promotedTitle != nil && snapshot.sections.first?.id == snapshot.effortSectionID
        return VStack(alignment: .leading, spacing: theme.space.s0) {
            heading(
                promotedTitle ?? L("Model options"),
                info: promotedTitle != nil ? snapshot.sections.first?.info : nil,
                lessonAnchor: effortIsPromoted ? "lessons.modelPicker.effort" : nil)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: ChatPickerLayout.sectionSpacing) {
                        ForEach(snapshot.sections) { section in
                            optionsSection(section, in: snapshot, showsTitle: promotedTitle == nil)
                                .nativeCatalogTarget(["component.library.26.elements.layout.sectionGap"], "Between option sections")
                        }
                    }
                }
                .onChange(of: focus) { _, key in
                    if let key, Self.isOptionsFocusKey(key) { proxy.scrollTo(key) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func optionsSection(
        _ section: ChatPickerOptionsSnapshot.Section,
        in snapshot: ChatPickerOptionsSnapshot,
        showsTitle: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s0) {
            if showsTitle, let title = section.title {
                PickerCardSectionTitle(title: title, assignmentFamily: 26, info: section.info) { EmptyView() }
                    .lessonAnchor(
                        section.id == snapshot.effortSectionID ? "lessons.modelPicker.effort" : nil,
                        radius: theme.radius.small)
            }
            VStack(spacing: ChatPickerLayout.rowSpacing) {
                ForEach(section.rows) { row in
                    ChatPickerRow(title: row.label,
                                  selected: row.selected,
                                  focused: keyboardNavigation && focus == row.id, icon: { EmptyView() },
                                  tag: row.tag) {
                        perform(row.action, displayedFor: snapshot)
                    }
                    .focused($focus, equals: row.id)
                    .id(row.id)
                    .help(row.help)
                }
            }
            if let footnote = section.footnote {
                PickerCardFootnote(text: footnote, assignmentFamily: 26)
                    .padding(.top, theme.space.s6)
            }
            if let reset = section.reset {
                footerButton(reset.label, key: reset.id, icon: "arrow.uturn.backward") {
                    perform(reset.action, displayedFor: snapshot)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(reset.id)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(section.title ?? section.rows.first?.label ?? "")
    }

    private func reasoningFooter(_ footer: ChatPickerOptionsSnapshot.Footer, in snapshot: ChatPickerOptionsSnapshot) -> some View {
        VStack(spacing: theme.space.s0) {
            ThemeHairlineDivider()
            HStack(spacing: theme.space.s12) {
                Text(footerSummary(footer.summary))
                    .modelPickerTextStyle(.bodySmall, property: "text")
                    .modelPickerInk("secondary", fallback: theme.text.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if case .reasoningDefault(let kind) = footer.link.action {
                    PickerCardTextLink(title: footer.link.label, icon: kind.icon,
                                       focused: keyboardNavigation && focus == footer.link.id,
                                       fillsWidth: false, assignmentFamily: 26) {
                        perform(footer.link.action, displayedFor: snapshot)
                    }
                    .focused($focus, equals: footer.link.id)
                    .fixedSize()
                    .help(footer.link.help)
                }
            }
            .padding(.leading, ChatPickerLayout.padding + PickerCardMetrics.rowInset)
            .padding(.trailing, ChatPickerLayout.padding)
            .frame(maxHeight: .infinity)
        }
        .frame(height: ChatPickerLayout.footerHeight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-model-picker-reasoning-default")
    }

    /// The footer's state line, with the Markdown-emphasized choice in primary ink.
    private func footerSummary(_ markdown: String) -> AttributedString {
        var text = (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
        let emphasized = text.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map(\.range)
        for range in emphasized { text[range].foregroundColor = theme.text.primary }
        return text
    }

    /// Apply an options-column action against the live control. Guarded so a
    /// retained (clipping-away) snapshot for a previous model can never write
    /// into the newly selected model's options.
    private func perform(_ action: ChatPickerOptionsSnapshot.Action, displayedFor snapshot: ChatPickerOptionsSnapshot) {
        guard optionsAreRevealed, let control, optionsOwnerID == snapshot.modelID else { return }
        switch action {
        case .thinking(let enabled):
            guard let thinking = control.thinking else { return }
            thinking.onSetEnabled(enabled)
        case .segment(let optionID, let segmentID):
            guard let option = control.options.first(where: { $0.id == optionID }),
                case .segmented(let segments) = option.kind,
                segments.contains(where: { $0.id == segmentID })
            else { return }
            control.onChange(optionID, .string(segmentID))
        case .toggle(let optionID):
            guard let option = control.options.first(where: { $0.id == optionID }),
                case .toggle = option.kind
            else { return }
            control.onChange(optionID, .bool(!control.effectiveToggleValue(for: option)))
        case .reset(let optionID):
            guard control.canResetOption(optionID) else { return }
            control.onChange(optionID, nil)
        case .reasoningDefault(let kind):
            guard let action = control.reasoningDefault?.action, action.kind == kind else { return }
            action.perform()
        }
    }

    private func footerButton(_ title: String, key: String, icon: String, action: @escaping () -> Void) -> some View {
        PickerCardTextLink(title: title, icon: icon, focused: keyboardNavigation && focus == key, assignmentFamily: 26, action: action)
            .focused($focus, equals: key)
    }

    private func chooseProvider(_ item: ChatModelPickerProvider) {
        guard item.isActive else {
            item.isLocal ? onExploreLocal() : onExploreCloud()
            return
        }
        browsedProviderID = item.id
        search = ""
    }

    @ViewBuilder private func providerIcon(_ provider: ChatModelPickerProvider) -> some View {
        if case .harness(let kind) = provider.kind {
            if kind == .claudeCode {
                Image("provider-logo-anthropic", bundle: .module).resizable().scaledToFit().frame(width: ChatPickerLayout.providerIconSize, height: ChatPickerLayout.providerIconSize)
            } else {
                Image(systemName: "terminal").frame(width: ChatPickerLayout.providerIconSize)
            }
        } else if provider.isLocal {
            Image(systemName: "desktopcomputer").frame(width: ChatPickerLayout.providerIconSize)
        } else if provider.isOsaurusCloud {
            Image("osaurus-logo", bundle: .module).resizable().renderingMode(.template).scaledToFit().frame(width: ChatPickerLayout.providerIconSize, height: ChatPickerLayout.providerIconSize)
        } else {
            let name = provider.title.lowercased()
            if name.contains("openai") || name.contains("chatgpt") {
                Image("provider-logo-openai", bundle: .module).resizable().scaledToFit().frame(width: ChatPickerLayout.providerIconSize, height: ChatPickerLayout.providerIconSize)
            } else if name.contains("claude") || name.contains("anthropic") {
                Image("provider-logo-anthropic", bundle: .module).resizable().scaledToFit().frame(width: ChatPickerLayout.providerIconSize, height: ChatPickerLayout.providerIconSize)
            } else {
                Image(systemName: "network").frame(width: ChatPickerLayout.providerIconSize)
            }
        }
    }

    private var focusColumns: [[String]] {
        if optionsOnly { return [currentOptions?.focusKeys ?? []] }
        var modelKeys = harnessOptions.map(\.id) + models.flatMap { model in
            provider?.isOsaurusCloud == true
                ? ["model:\(model.id)", "favorite:\(model.id)"] : ["model:\(model.id)"]
        }
        if provider?.isLocal == true || provider?.isOsaurusCloud == true { modelKeys.append("more") }
        var columns = [providers.map { "provider:\($0.id)" }, modelKeys]
        if optionsAreRevealed, let currentOptions {
            columns.append(currentOptions.focusKeys)
        }
        return columns
    }

    private func moveFocus(_ direction: MoveCommandDirection) {
        guard focus != "search" else { return }
        let columns = focusColumns.filter { !$0.isEmpty }
        guard let focus, let column = columns.firstIndex(where: { $0.contains(focus) }),
            let row = columns[column].firstIndex(of: focus) else { return }
        let logicalDirection: MoveCommandDirection
        if layoutDirection == .rightToLeft && direction == .left { logicalDirection = .right }
        else if layoutDirection == .rightToLeft && direction == .right { logicalDirection = .left }
        else { logicalDirection = direction }
        switch logicalDirection {
        case .up: self.focus = columns[column][max(0, row - 1)]
        case .down: self.focus = columns[column][min(columns[column].count - 1, row + 1)]
        case .left where column > 0: self.focus = columns[column - 1].first
        case .right where column + 1 < columns.count: self.focus = columns[column + 1].first
        default: break
        }
    }
}

/// A native button supplies activation and accessibility; focus and hover use
/// the same row shape, with a neutral keyboard underline distinct from selection.
/// Info icon beside a picker group title. Hovering previews its card; a click
/// keeps the card open so its link can be reached.
private struct PickerGroupInfoButton<Card: View>: View {
    let label: String
    let hint: String
    @ViewBuilder let card: () -> Card
    @Environment(\.theme) private var theme
    @State private var pinned = false

    var body: some View {
        Button {
            pinned.toggle()
        } label: {
            Image(systemName: "info.circle")
                .glyphSize(.footnote)
                .foregroundStyle(theme.text.tertiary)
                .contentShape(Rectangle())
        }
        .assignedBasePlainButtonStyle()
        .pickerHoverCard(pinned: $pinned, card: card)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }
}

/// Shows `accessory` over a row's trailing edge while the row is hovered or
/// `pinned` (keyboard focus), and tells the row so it keeps its hover wash
/// under the accessory and gives up its trailing checkmark.
private struct RowHoverAccessory<Row: View, Accessory: View>: View {
    var enabled = true
    var pinned = false
    @ViewBuilder let row: (_ revealed: Bool) -> Row
    @ViewBuilder let accessory: () -> Accessory
    @State private var hovered = false

    var body: some View {
        let revealed = enabled && (hovered || pinned)
        row(revealed)
            .overlay(alignment: .trailing) {
                if revealed { accessory() }
            }
            .onHover { hovered = enabled && $0 }
    }
}

private struct ChatPickerRow<Icon: View>: View {
    let title: String
    /// Right-aligned figure after the title (a Cloud model's price).
    var detail: String? = nil
    let selected: Bool
    var muted = false
    var explore = false
    var focused = false
    @ViewBuilder let icon: () -> Icon
    var tag: ChatPickerOptionsSnapshot.Tag? = nil
    var trailingSymbol: String? = nil
    /// Keeps the checkmark's slot on every row so `detail` figures line up,
    /// and leaves it empty while `hoverOverride` shows an accessory there.
    var reservesTrailingSlot = false
    /// Hover owned by a wrapper whose overlay would otherwise take the
    /// pointer away from this row.
    var hoverOverride = false
    var help: String? = nil
    let action: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var inspectorEnabled
    @State private var hovered = false

    private var subduedTextColor: Color { theme.isDark ? theme.text.tertiary : theme.text.secondary }

    var body: some View {
        let hovered = self.hovered || hoverOverride
        let quiet = muted && !hovered && !focused
        return Button(action: action) {
            HStack(spacing: ModelPickerInspectionStyle.metric("elements.row.gap", theme.space.s8, theme)) {
                icon().accessibilityHidden(true)
                Text(title)
                    .modelPickerTextStyle(.bodySmall, property: "elements.row.label")
                    .modelPickerInk("elements.row.foreground", fallback: quiet ? subduedTextColor : theme.text.primary, muted: quiet)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                if let detail {
                    Text(verbatim: detail)
                        .modelPickerTextStyle(.footnote, property: "elements.row.caption")
                        .modelPickerInk("elements.row.secondary", fallback: subduedTextColor, muted: quiet)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
                if let tag {
                    StatusChip(tag.label, tone: tag.outlined ? .neutral : .accent)
                        .accessibilityHidden(true)
                }
                if explore && (hovered || focused) {
                    Text("Explore", bundle: .module)
                        .modelPickerTextStyle(.footnote, property: "elements.row.caption")
                        .padding(.horizontal, theme.space.s6).padding(.vertical, theme.space.s2)
                        .background(theme.surface.canvas, in: Capsule())
                } else if reservesTrailingSlot {
                    Group {
                        if selected && !hoverOverride {
                            Image(systemName: "checkmark").glyphSize(.footnote, weight: .medium)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: ChatPickerLayout.trailingSlotWidth)
                    .accessibilityHidden(true)
                } else if selected {
                    Image(systemName: "checkmark").glyphSize(.footnote, weight: .medium)
                        .accessibilityHidden(true)
                } else if let trailingSymbol {
                    Image(systemName: trailingSymbol).glyphSize(.footnote).accessibilityHidden(true)
                }
            }
            .modelPickerInk("elements.row.accent", fallback: quiet ? theme.text.tertiary : theme.text.primary, muted: quiet)
            .modelPickerRowChrome(selected: selected, hovered: hovered, focused: focused)
            .overlay {
                if focused {
                    VStack {
                        Spacer()
                        Rectangle().fill(theme.text.secondary).frame(height: 1).padding(.horizontal, theme.space.s12)
                    }
                }
            }
        }
        .nativeCatalogTarget(["radius", "padding", "height", "background", "selected", "hover", "foreground", "label", "gap"].map { "component.library.26.elements.row." + $0 } + ["component.library.26.elements.layout.rowGap"], "Row \(title)")
        .assignedBasePlainButtonStyle()
        .focusable()
        .focusEffectDisabled()
        .onHover { self.hovered = $0 }
        .onKeyPress(keys: [.return, .space]) { key in
            guard inspectorEnabled, key.isUnmodified else { return .ignored }
            if key.phase == .down { action() }
            return .handled
        }
        .accessibilityValue([selected ? L("Selected") : nil, tag?.label].compactMap { $0 }.joined(separator: ", "))
        .help(help ?? title)
    }
}
