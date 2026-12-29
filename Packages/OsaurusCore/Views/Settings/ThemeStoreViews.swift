//
//  ThemeStoreViews.swift
//  osaurus
//
//  Custom themes on store.osaurus.ai. A theme publishes through the same
//  Share sheet as workflows and agent templates (`ShareWorkflowSheet`,
//  wrapped as a `kind: theme` template) and comes back through the same
//  `osaurus://templates-import` link; this file holds what is theme-only:
//  the words, a compiled light/dark preview, and the install review.
//

import SwiftUI

enum ThemeStoreCopy {
    static let storeURL = URL(string: "https://store.osaurus.ai/themes")!

    /// "Light and dark · Warm · Teal · High contrast".
    static func facts(_ document: ThemeDocument) -> [String] {
        var parts: [String] = []
        switch document.appearance {
        case .both: parts.append(L("Light and dark"))
        case .light: parts.append(L("Light only"))
        case .dark: parts.append(L("Dark only"))
        }
        parts.append(document.preferences.tone.label)
        switch document.preferences.accent {
        case .swatch(let swatch): parts.append(swatch.label)
        case .custom: parts.append(L("Custom accent"))
        }
        if document.preferences.contrast == .high { parts.append(L("High contrast")) }
        return parts
    }

    static func summary(_ document: ThemeDocument) -> String { facts(document).joined(separator: " · ") }

    /// The fonts a theme names that this Mac doesn't have; they fall back
    /// to the system font.
    static func missingFonts(_ document: ThemeDocument) -> [String] {
        let readability = document.preferences.readability
        let installed = Set(NSFontManager.shared.availableFontFamilies.map { $0.lowercased() })
        return [readability.uiFont, readability.codeFont]
            .filter { $0 != ThemeReadability.systemFont && !installed.contains($0.lowercased()) }
    }

    static func liveFootnote(_ visibility: WorkflowVisibility) -> String {
        visibility == .public
            ? L("Anyone can find it, preview its colors, and install it. Themes hold colors, type and layout choices only.")
            : L("Anyone with the link can preview its colors and install it. Themes hold colors, type and layout choices only.")
    }
}

/// A theme's compiled light and dark tiles, as its library card shows them.
struct ThemeDocumentHero: View {
    @Environment(\.theme) private var theme
    let document: ThemeDocument

    @State private var modes: [any ThemeProtocol] = []

    var body: some View {
        SettingsThemeCardHero(modes: modes.isEmpty ? [theme] : modes)
            .task(id: document) {
                guard let compiled = try? await ThemeCompiler.compileDetached(document, highContrast: false) else {
                    return
                }
                modes = ThemePreviewCache.entry(document, compiled).modes
            }
    }
}

/// What a theme template sets, in the template review.
struct ThemeTemplateDetail: View {
    @Environment(\.theme) private var theme
    let document: ThemeDocument

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            ThemeDocumentHero(document: document)
                .frame(height: 120)
                .clipShape(RoundedRectangle(cornerRadius: theme.radius.medium))
            Text(verbatim: ThemeStoreCopy.summary(document))
                .font(SettingsFont.rowDescription)
                .foregroundColor(theme.text.secondary)
            let missing = ThemeStoreCopy.missingFonts(document)
            if !missing.isEmpty {
                Text(verbatim: L("Uses \(ListFormatter.localizedString(byJoining: missing)), which this Mac doesn't have. The system font is used instead."))
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if document.hasOverrides {
                Text(verbatim: L("Includes \(document.overrides?.tokens.count ?? 0) expert color and type overrides."))
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
            }
        }
    }
}

/// A theme opened from a store link: what it looks like, who signed it,
/// then Install. Nothing is saved until the user confirms.
struct ThemeInstallSheet: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var store = ThemeLibraryStore.shared

    let template: Template
    let document: ThemeDocument
    let registry: RegistryImportSource?
    let onClose: () -> Void

    @State private var replaces = true
    @State private var applies = true
    @State private var previewing = false
    @State private var failure: String?

    private var existing: ThemeDocument? { store.themes.first { $0.id == document.id } }

    var body: some View {
        VStack(spacing: theme.space.s0) {
            SettingsSheetHeader(
                icon: "paintpalette", title: existing == nil ? "Install Theme" : "Update Theme",
                subtitleText: template.name, onClose: close)
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    TemplateImportReviewView(template: template)
                    VStack(spacing: theme.space.s0) {
                        SettingsToggle(
                            title: L("Preview in Osaurus"),
                            description: L("Paints every window with it until you install or cancel."),
                            verbatim: true, isOn: $previewing)
                        if let existing {
                            SettingsToggle(
                                title: L("Replace \"\(existing.name)\""),
                                description: L("Off adds it as a separate theme and leaves yours as it is."),
                                verbatim: true, isOn: $replaces)
                        }
                        SettingsToggle(title: L("Use It Now"), verbatim: true, isOn: $applies)
                    }
                    .settingsChrome(.card)
                    if let failure {
                        Text(verbatim: failure)
                            .font(SettingsFont.caption)
                            .foregroundColor(theme.status.error.foreground)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(theme.settingsSheetInset)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            SettingsSheetFooter(
                primary: SettingsSheetFooter.Action(label: existing == nil ? "Install" : "Update", handler: install),
                secondary: SettingsSheetFooter.Action(label: "Cancel", handler: close))
        }
        .fittedSheetFrame(width: 560, height: 620)
        .settingsSheetSurface()
        .onChange(of: previewing) { _, on in
            if on { ThemeManager.shared.applyLiveDraft(document) } else { ThemeManager.shared.endLiveDraft() }
        }
        .onDisappear { ThemeManager.shared.endLiveDraft() }
    }

    private func close() {
        ThemeManager.shared.endLiveDraft()
        onClose()
    }

    private func install() {
        let result = existing == nil ? "new" : (replaces ? "update" : "copy")
        do {
            let saved = try store.installFromStore(document, replacing: existing != nil && replaces)
            ThemeManager.shared.endLiveDraft()
            if applies { ThemeManager.shared.setActiveTheme(saved.id) }
            if let registry {
                Task { @MainActor in _ = await WorkflowShareService.shared.recordInstall(registry) }
            }
            FeatureTelemetry.templateImported(
                kind: TemplateKind.theme.rawValue, origin: registry == nil ? "file" : "registry", result: result)
            _ = ToastManager.shared.success(L("Installed \"\(saved.name)\""))
            onClose()
        } catch {
            failure = error.localizedDescription
        }
    }
}
