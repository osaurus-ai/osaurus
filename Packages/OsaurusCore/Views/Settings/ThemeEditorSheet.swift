//
//  ThemeEditorSheet.swift
//  osaurus
//
//  The simple theme editor (accent, tone, contrast, corners, transparency, readability, outlines)
//  and the JSON editor for everything else. Both paint the draft app-wide
//  while open, and Cancel puts the saved theme back.
//

import SwiftUI

// MARK: - Editor

struct ThemeEditorSheet: View {
    @Environment(\.theme) private var environmentTheme
    @Environment(\.inspectorSheetPreviewTheme) private var usesPreviewTheme
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var store = ThemeLibraryStore.shared

    let original: ThemeDocument
    let isNew: Bool
    /// Saves the draft and hands the saved theme to the JSON editor.
    let onEditJSON: (ThemeDocument) -> Void
    let onClose: () -> Void

    @State private var draft: ThemeDocument
    @State private var customAccent: String
    @State private var customOutline: String
    @State private var customHover: String
    @State private var preview: ThemePreviewCache.Entry?
    @State private var errorMessage: String?
    @State private var tab: EditorTab = .colors
    /// Nil follows the app's current appearance.
    @State private var previewMode: PreviewMode?

    /// Sheets are presented outside the page's environment, so the editor
    /// paints with the live theme (the draft, while it is open).
    private var theme: any ThemeProtocol { usesPreviewTheme ? environmentTheme : themeManager.currentTheme }

    /// One group of choices at a time; the preview beside them never moves.
    enum EditorTab: String, AnimatedTabItem {
        case colors, readability, outlines, window, chat, advanced

        var title: String {
            switch self {
            case .colors: return L("Colors")
            case .readability: return L("Readability")
            case .outlines: return L("Outlines")
            case .window: return L("Window")
            case .chat: return L("Chat")
            case .advanced: return L("Advanced")
            }
        }
    }

    enum PreviewMode: Hashable {
        case light, dark

        var label: String { self == .dark ? L("Dark") : L("Light") }
    }

    private static let size = CGSize(width: 1080, height: 800)
    private static let previewWidth: CGFloat = 420

    init(original: ThemeDocument, isNew: Bool, onEditJSON: @escaping (ThemeDocument) -> Void, onClose: @escaping () -> Void) {
        self.original = original
        self.isNew = isNew
        self.onEditJSON = onEditJSON
        self.onClose = onClose
        _draft = State(initialValue: original)
        if case .custom(let hex) = original.preferences.accent {
            _customAccent = State(initialValue: hex)
        } else {
            _customAccent = State(initialValue: ThemeGenerator.previewAccent(original.preferences.accent).light)
        }
        let accent = String(ThemeGenerator.previewAccent(original.preferences.accent).light.prefix(7))
        func custom(_ choice: ThemeInkChoice) -> String {
            if case .custom(let hex) = choice { return hex }
            return accent
        }
        _customOutline = State(initialValue: custom(original.preferences.resolvedOutlines.color))
        _customHover = State(initialValue: custom(original.preferences.resolvedActivityHover.color))
    }

    private var trimmedName: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameConflict: Bool {
        store.all.contains { $0.id != draft.id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }
    }

    var body: some View {
        VStack(spacing: theme.space.s0) {
            SettingsSheetHeader(
                icon: "paintpalette",
                title: isNew ? "New Theme" : "Edit Theme",
                subtitle: "Changes preview across Osaurus while this is open.",
                onClose: cancel
            )
            HStack(spacing: theme.space.s0) {
                editorColumn
                ThemeHairlineDivider(axis: .vertical, color: theme.border.default)
                previewColumn
                    .frame(width: Self.previewWidth)
            }
            .frame(maxHeight: .infinity)
            footer
        }
        .fittedSheetFrame(width: Self.size.width, height: Self.size.height)
        .settingsSheetSurface()
        .environment(\.theme, theme)
        .onAppear { themeManager.applyLiveDraft(draft) }
        .onChange(of: draft) { _, newValue in themeManager.applyLiveDraft(newValue) }
        .onDisappear { themeManager.endLiveDraft() }
        .task(id: CompileKey(document: draft, highContrast: themeManager.systemIncreaseContrast)) {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let document = draft
            let result = try? await ThemeCompiler.compileDetached(document, highContrast: themeManager.systemIncreaseContrast)
            guard !Task.isCancelled else { return }
            preview = result.map { ThemePreviewCache.entry(document, $0) }
        }
    }

    private var footer: some View {
        var footer = SettingsSheetFooter(
            primary: .init(
                label: isNew ? "Create Theme" : "Save Changes",
                isEnabled: !trimmedName.isEmpty && !nameConflict,
                handler: save
            ),
            secondary: .init(label: "Cancel", handler: cancel),
            warning: errorMessage ?? (nameConflict ? L("A theme with this name already exists.") : nil)
        )
        footer.handlesEscape = false
        return footer
    }

    private struct CompileKey: Equatable {
        let document: ThemeDocument
        let highContrast: Bool
    }

    // MARK: Editor column

    /// The name and tabs stay put; only the chosen tab's settings scroll.
    private var editorColumn: some View {
        VStack(alignment: .leading, spacing: theme.space.s0) {
            VStack(alignment: .leading, spacing: theme.space.s16) {
                SettingsTextFieldRow(label: "Name", text: $draft.name, placeholder: L("My Theme"))
                AnimatedTabSelector(selection: $tab)
            }
            .padding(.horizontal, theme.settingsSheetInset)
            .padding(.top, theme.settingsSheetInset)
            .padding(.bottom, theme.space.s16)
            ThemeHairlineDivider(color: theme.border.default)
            ScrollView {
                VStack(alignment: .leading, spacing: theme.settingsSectionGap) {
                    switch tab {
                    case .colors: colorsSection
                    case .readability: readabilitySection
                    case .outlines: outlinesSection
                    case .window: windowSection
                    case .chat: chatSection
                    case .advanced: advancedSection
                    }
                }
                .assignedTypography("component.library.17.text", fallback: SettingsFont.body)
                .foregroundColor(theme.text.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(theme.settingsSheetInset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Colors

    private var colorsSection: some View {
        SettingsSection {
            SettingsRow(
                title: "Accent",
                description: "Buttons, links and focus. Any color is adjusted to stay readable.",
                anchorId: "settings.general.themes.accent"
            ) {
                SettingsSwatchPicker(
                    swatches: swatches,
                    selection: accentSelection,
                    customColor: customAccentBinding,
                    customPreview: customPreview
                )
            }
            SettingsPickerRow(
                title: "Tone",
                description: "The tint of backgrounds and borders",
                anchorId: "settings.general.themes.tone",
                selection: $draft.preferences.tone,
                options: ThemeTone.allCases.map { .init($0, $0.label, verbatim: true) }
            )
            SettingsPickerRow(
                title: "Contrast",
                description: "High raises text and border contrast to 7:1",
                anchorId: "settings.general.themes.contrast",
                selection: $draft.preferences.contrast,
                options: ThemeContrastLevel.allCases.map { .init($0, $0.label, verbatim: true) }
            )
            SettingsPickerRow(
                title: "Appearance",
                description: "Lock this theme to light or dark, or follow the Appearance setting",
                anchorId: "settings.general.themes.appearance",
                selection: $draft.appearance,
                options: ThemeAppearance.allCases.map { .init($0, $0.label, verbatim: true) }
            )
        }
    }

    // MARK: Window

    private var windowSection: some View {
        SettingsSection {
            SettingsPickerRow(
                title: "Corners",
                anchorId: "settings.general.themes.corners",
                selection: $draft.preferences.corners,
                options: ThemeCorners.allCases.map { .init($0, $0.label, verbatim: true) }
            )
            SettingsPickerRow(
                title: "Transparency",
                description: "How much of the desktop shows through the icon rail and title bar",
                anchorId: "settings.general.themes.transparency",
                selection: $draft.preferences.transparency,
                options: ThemeTransparency.allCases.map { .init($0, $0.label, verbatim: true) }
            )
            SettingsPickerRow(
                title: "Scroll Bars",
                description: "When Scrolling hides them until you scroll. macOS's Always setting still wins.",
                anchorId: "settings.general.themes.scrollBars",
                selection: $draft.preferences.scrollBars,
                options: ThemeScrollBars.allCases.map { .init($0, $0.label, verbatim: true) }
            )
        }
    }

    // MARK: Chat

    private var chatSection: some View {
        SettingsSection {
            SettingsToggle(
                title: "Chat Minimap",
                description: "Message markers at the right edge of a chat. Hover them to jump to any message.",
                anchorId: "settings.general.themes.chatMinimap",
                isOn: $draft.preferences.chatMinimap
            )
            activityHoverRows
        }
    }

    // MARK: Preview column

    private var availableModes: [PreviewMode] {
        switch draft.appearance {
        case .both: return [.light, .dark]
        case .light: return [.light]
        case .dark: return [.dark]
        }
    }

    private var shownMode: PreviewMode {
        let wanted = previewMode ?? (theme.isDark ? .dark : .light)
        return availableModes.contains(wanted) ? wanted : availableModes[0]
    }

    private var shownModeBinding: Binding<PreviewMode> {
        Binding(get: { shownMode }, set: { previewMode = $0 })
    }

    private var previewTheme: any ThemeProtocol {
        preview?.modes.first { $0.isDark == (shownMode == .dark) } ?? theme
    }

    /// Stays still while the settings scroll, so every change shows at once.
    /// It scrolls on its own only when the window is too short to hold it.
    private var previewColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                HStack(spacing: theme.space.s8) {
                    Text("Preview", bundle: .module)
                        .font(SettingsFont.chip)
                        .foregroundColor(theme.text.secondary)
                    Spacer(minLength: theme.space.s8)
                    if availableModes.count > 1 {
                        AssignedBaseSegmentedPicker(
                            selection: shownModeBinding,
                            options: availableModes.map { .init($0, $0.label, verbatim: true) },
                            size: .compact
                        )
                        .accessibilityLabel(Text("Preview appearance", bundle: .module))
                    } else {
                        Text(verbatim: L("\(shownMode.label) only"))
                            .font(SettingsFont.rowDescription)
                            .foregroundColor(theme.text.tertiary)
                    }
                }
                SettingsThemePreview(theme: previewTheme)
                Text("Hover the rows to test", bundle: .module)
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                contrastFindings
            }
            .padding(theme.settingsSheetInset)
        }
        .frame(maxHeight: .infinity)
        .background(theme.surface.subtle)
    }

    @ViewBuilder private var contrastFindings: some View {
        if let findings = preview?.contrastFindings, !findings.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                ForEach(findings.prefix(4)) { finding in
                    SettingsFindingRow(severity: .warning, title: finding.message)
                }
            }
        }
    }

    // MARK: Readability

    private var readabilitySection: some View {
        SettingsSection {
            SettingsPickerRow(
                title: "Reading Size",
                description: "Larger chat and body text. Stacks with Text Size.",
                anchorId: "settings.general.themes.readingSize",
                selection: $draft.preferences.readability.readingSize,
                options: ThemeReadingSize.allCases.map { .init($0, $0.label, verbatim: true) }
            )
            SettingsPickerRow(
                title: "Line Spacing",
                anchorId: "settings.general.themes.lineSpacing",
                selection: $draft.preferences.readability.lineSpacing,
                options: ThemeLineSpacing.allCases.map { .init($0, $0.label, verbatim: true) }
            )
            SettingsRow(
                title: "Interface Font",
                description: "Readable families such as Atkinson Hyperlegible or Lexend appear once installed",
                anchorId: "settings.general.themes.uiFont"
            ) {
                SettingsFontPicker(kind: .ui, selection: $draft.preferences.readability.uiFont)
            }
            SettingsRow(title: "Code Font", description: "Code blocks and terminal output", anchorId: "settings.general.themes.codeFont") {
                SettingsFontPicker(kind: .code, selection: $draft.preferences.readability.codeFont)
            }
            SettingsToggle(
                title: "Larger Controls",
                description: "Taller buttons, fields and rows",
                anchorId: "settings.general.themes.largerControls",
                isOn: $draft.preferences.readability.largerControls
            )
        }
    }

    // MARK: Outlines

    private var outlinesSection: some View {
        SettingsSection {
            SettingsSlider(
                title: "Outline Thickness",
                valueText: Self.points(draft.preferences.resolvedOutlines.width),
                description: "Borders around cards and fields. Focus rings follow.",
                value: $draft.preferences.resolvedOutlines.width,
                range: ThemeOutlines.widthRange,
                step: 0.5,
                anchorId: "settings.general.themes.outlines"
            )
            SettingsRow(
                title: "Outline Color",
                description: "Field and focus outlines stay readable whatever you pick",
                anchorId: "settings.general.themes.outlineColor"
            ) {
                SettingsSwatchPicker(
                    swatches: inkSwatches(baseLabel: L("Tone"), base: toneInk),
                    selection: inkSelection($draft.preferences.resolvedOutlines.color),
                    customColor: customInkBinding($customOutline, into: $draft.preferences.resolvedOutlines.color),
                    customPreview: Color(themeHex: customOutline)
                )
            }
            SettingsSlider(
                title: "Outline Opacity",
                valueText: Self.percent(draft.preferences.resolvedOutlines.opacity),
                value: $draft.preferences.resolvedOutlines.opacity,
                range: ThemeOutlines.opacityRange,
                step: 0.05,
                anchorId: "settings.general.themes.outlineOpacity"
            )
        }
    }

    // MARK: Activity Hover

    @ViewBuilder private var activityHoverRows: some View {
        SettingsRow(
            title: "Activity Hover",
            description: "Work summaries, tool calls, thoughts and file changes in a chat while the pointer is over them",
            anchorId: "settings.general.themes.activityHover"
        ) {
            SettingsSwatchPicker(
                swatches: inkSwatches(baseLabel: L("Default"), base: hoverInk),
                selection: inkSelection($draft.preferences.resolvedActivityHover.color),
                customColor: customInkBinding($customHover, into: $draft.preferences.resolvedActivityHover.color),
                customPreview: Color(themeHex: customHover)
            )
        }
        SettingsSlider(
            title: "Activity Hover Opacity",
            valueText: Self.percent(draft.preferences.resolvedActivityHover.opacity),
            description: "0% leaves the row unfilled",
            value: $draft.preferences.resolvedActivityHover.opacity,
            range: ThemeActivityHover.opacityRange,
            step: 0.01,
            anchorId: "settings.general.themes.activityHoverOpacity"
        )
    }

    // MARK: Ink choices

    private var toneInk: Color {
        Color(themeHex: draft.preferences.tone.primitives["neutral/500"]?[theme.isDark ? "dark" : "light"] ?? "#898681")
    }

    /// The built-in wash's ink, shown opaque so the swatch reads.
    private var hoverInk: Color {
        let wash = draft.preferences.tone.primitives["alpha/contrast-8"]?[theme.isDark ? "dark" : "light"] ?? "#423E3A"
        return Color(themeHex: String(wash.prefix(7)))
    }

    private func inkSwatches(baseLabel: String, base: Color) -> [SettingsSwatchPicker.Swatch] {
        let accent = ThemeGenerator.previewAccent(draft.preferences.accent, tone: draft.preferences.tone)
        return [
            .init(id: "base", label: baseLabel, color: base),
            .init(id: "accent", label: L("Accent"), color: Color(themeHex: theme.isDark ? accent.dark : accent.light)),
        ]
    }

    private func inkSelection(_ choice: Binding<ThemeInkChoice>) -> Binding<String?> {
        Binding(
            get: {
                switch choice.wrappedValue {
                case .base: return "base"
                case .accent: return "accent"
                case .custom: return nil
                }
            },
            set: { id in
                if id == "base" { choice.wrappedValue = .base } else if id == "accent" { choice.wrappedValue = .accent }
            }
        )
    }

    private func customInkBinding(_ hex: Binding<String>, into choice: Binding<ThemeInkChoice>) -> Binding<String> {
        Binding(
            get: { hex.wrappedValue },
            set: { newValue in
                hex.wrappedValue = newValue
                choice.wrappedValue = .custom(newValue)
            }
        )
    }

    private static func points(_ value: Double) -> String {
        String(format: "%g pt", value)
    }

    private static func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    // MARK: Advanced

    @ViewBuilder private var advancedSection: some View {
        if draft.hasOverrides {
            SettingsCallout(
                icon: "curlybraces",
                title: L("This theme has JSON edits"),
                message: L("\(draft.overrides?.tokens.count ?? 0) tokens set in JSON take precedence over the choices above.")
            ) {
                SettingsButton(.secondary, "Edit JSON…") { saveThen(onEditJSON) }
            }
        } else {
            SettingsSection {
                SettingsRow(
                    title: "Edit JSON",
                    description: "Fine-tune any color, size or font token. Values are kept within safe ranges.",
                    anchorId: "settings.general.themes.json"
                ) {
                    SettingsButton(.secondary, "Edit JSON…") { saveThen(onEditJSON) }
                }
            }
        }
    }

    // MARK: Accent

    private var swatches: [SettingsSwatchPicker.Swatch] {
        ThemeAccentSwatch.allCases.map { swatch in
            let pair = ThemeGenerator.previewAccent(.swatch(swatch), tone: draft.preferences.tone)
            return .init(id: swatch.rawValue, label: swatch.label, color: Color(themeHex: theme.isDark ? pair.dark : pair.light))
        }
    }

    private var customPreview: Color {
        let pair = ThemeGenerator.previewAccent(.custom(customAccent), tone: draft.preferences.tone)
        return Color(themeHex: theme.isDark ? pair.dark : pair.light)
    }

    private var accentSelection: Binding<String?> {
        Binding(
            get: {
                if case .swatch(let swatch) = draft.preferences.accent { return swatch.rawValue }
                return nil
            },
            set: { id in
                guard let id, let swatch = ThemeAccentSwatch(rawValue: id) else { return }
                draft.preferences.accent = .swatch(swatch)
            }
        )
    }

    private var customAccentBinding: Binding<String> {
        Binding(
            get: { customAccent },
            set: { hex in
                customAccent = hex
                draft.preferences.accent = .custom(hex)
            }
        )
    }

    // MARK: Actions

    private func persist() throws -> ThemeDocument {
        var document = draft
        document.name = trimmedName
        return try store.save(document)
    }

    private func save() {
        do {
            let saved = try persist()
            themeManager.setActiveTheme(saved.id)
            themeManager.endLiveDraft()
            onClose()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveThen(_ next: (ThemeDocument) -> Void) {
        guard !trimmedName.isEmpty, !nameConflict else { return }
        do {
            next(try persist())
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func cancel() {
        themeManager.endLiveDraft()
        onClose()
    }
}

// MARK: - JSON Editor

struct ThemeJSONSheet: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var store = ThemeLibraryStore.shared

    let original: ThemeDocument
    let onClose: () -> Void

    @State private var text: String
    @State private var validation: ThemeJSONValidation
    @State private var saveFindings: [ThemePolicyFinding] = []

    init(original: ThemeDocument, onClose: @escaping () -> Void) {
        self.original = original
        self.onClose = onClose
        let text = ThemeDocumentCodec.encodeString(original)
        _text = State(initialValue: text)
        _validation = State(initialValue: ThemeTokenPolicy.validateJSON(text, base: ThemeCompiler.library))
    }

    private var findings: [SettingsJSONEditor.Finding] {
        (validation.findings + saveFindings).map {
            .init(id: $0.id, severity: $0.severity == .error ? .error : .warning, message: $0.message, line: $0.line)
        }
    }

    var body: some View {
        SettingsSheet(
            icon: "curlybraces",
            title: "Edit JSON",
            subtitle: "Token values outside safe ranges are clamped or rejected.",
            width: SettingsSheetWidth.wide,
            primary: .init(label: "Save Changes", isEnabled: !validation.hasErrors, handler: save),
            secondary: .init(label: "Cancel", handler: cancel),
            onClose: cancel
        ) {
            SettingsJSONEditor(text: $text, findings: findings)
            HStack(spacing: theme.settingsControlGap) {
                SettingsButton(.secondary, "Reset to Preferences", icon: "arrow.uturn.backward") { resetOverrides() }
                    .disabled(!(validation.document?.hasOverrides ?? false))
                    .help(Text("Remove every JSON token edit and keep the simple choices", bundle: .module))
                Spacer(minLength: 0)
                SettingsButton(.tertiary, "Reveal in Finder", icon: "folder") { store.revealInFinder(id: original.id) }
            }
        }
        .onChange(of: text) { _, newValue in
            saveFindings = []
            validation = ThemeTokenPolicy.validateJSON(newValue, base: ThemeCompiler.library)
            if var document = validation.document {
                document.id = original.id
                themeManager.applyLiveDraft(document)
            }
        }
        .onDisappear { themeManager.endLiveDraft() }
    }

    @Environment(\.theme) private var theme

    private func resetOverrides() {
        guard var document = validation.document else { return }
        document.overrides = nil
        text = ThemeDocumentCodec.encodeString(document)
    }

    private func save() {
        let result = store.updateJSON(id: original.id, text: text)
        guard result.document != nil, !result.hasErrors else {
            saveFindings = result.findings.filter { $0.severity == .error }
            return
        }
        themeManager.endLiveDraft()
        onClose()
    }

    private func cancel() {
        themeManager.endLiveDraft()
        onClose()
    }
}
