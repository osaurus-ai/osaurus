//
//  ExportChooserSheet.swift
//  osaurus
//
//  Two-page chooser presented as themed-alert custom content. Page 1
//  selects the export format; page 2 surfaces opt-in timing and content
//  toggles (defaults remembered across exports via UserDefaults).
//

import SwiftUI

struct ExportChooserSheet: View {
    let session: ChatSessionData
    /// Invoked when the user taps Export on page 2. The caller is
    /// responsible for dismissing the alert and running the export.
    let onExport: (ChatSessionSidebar.ExportFormat, ChatExportOptions) -> Void

    @Environment(\.theme) private var theme
    @State private var page: Page = .format
    @State private var direction: SlideDirection = .forward
    @State private var selectedFormat: ChatSessionSidebar.ExportFormat?
    @State private var options: ChatExportOptions = ChatExportOptions.loadLast()
    @State private var hydrated: ChatSessionExportCoordinator.ExportAvailability?

    private enum Page { case format, options }
    private enum SlideDirection { case forward, backward }

    private let contentWidth: CGFloat = 372
    private var pageHeight: CGFloat { page == .format ? 260 : 380 }

    /// Disable the timing toggles if no turn carries timing data so users
    /// aren't tricked into selecting flags that would produce nothing.
    private var hasTimingData: Bool {
        session.hasAnyTimingData || hydrated?.timing == true
    }

    private var hasThinking: Bool {
        session.hasAnyThinking || hydrated?.thinking == true
    }

    var body: some View {
        ZStack {
            pageBody
                .id(page)
                .transition(slideTransition)
        }
        .frame(width: contentWidth, height: pageHeight, alignment: .top)
        .task(id: session.id) {
            hydrated = nil
            let available = await ChatSessionExportCoordinator.exportAvailability(metadataSession: session)
            guard !Task.isCancelled else { return }
            hydrated = available
        }
    }

    @ViewBuilder
    private var pageBody: some View {
        switch page {
        case .format: formatPage
        case .options: optionsPage
        }
    }

    private func navigate(to next: Page, direction: SlideDirection) {
        self.direction = direction
        withAnimation(theme.motion.springAnimation) {
            page = next
        }
    }

    private var slideTransition: AnyTransition {
        let dx: CGFloat = 32
        let inOffset = direction == .forward ? dx : -dx
        let outOffset = direction == .forward ? -dx : dx
        return .asymmetric(
            insertion: .offset(x: inOffset).combined(with: .opacity),
            removal: .offset(x: outOffset).combined(with: .opacity)
        )
    }

    // MARK: - Page 1: format

    private var formatPage: some View {
        VStack(spacing: theme.space.s0) {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                Text("Choose a format to export this conversation.", bundle: .module)
                    .textStyle(.bodySmall)
                    .foregroundColor(theme.text.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, theme.space.s4)

                formatRow(.markdown, icon: "doc.text", label: "Markdown")
                formatRow(.pdf, icon: "doc.richtext", label: "PDF")
                formatRow(.zip, icon: "doc.zipper", label: "Zip Bundle")
            }

            Spacer(minLength: 0)

            SettingsSheetFooter(
                primary: .init(label: "Next", isEnabled: selectedFormat != nil) {
                    navigate(to: .options, direction: .forward)
                },
                embedded: true
            )
        }
        .frame(width: contentWidth, height: pageHeight)
    }

    private func formatRow(_ format: ChatSessionSidebar.ExportFormat, icon: String, label: LocalizedStringKey)
        -> some View
    {
        let isSelected = selectedFormat == format
        return Button {
            selectedFormat = format
        } label: {
            HStack(spacing: theme.space.s10) {
                Image(systemName: icon)
                    .glyphSize(.body)
                    .foregroundColor(isSelected ? theme.text.primary : theme.text.secondary)
                    .frame(width: 18)
                Text(label, bundle: .module)
                    .textStyle(.label)
                    .foregroundColor(theme.text.primary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .glyphSize(.footnote, weight: .bold)
                        .foregroundColor(theme.text.primary)
                }
            }
            .padding(.horizontal, theme.space.s12)
            .padding(.vertical, theme.space.s10)
            .background(
                RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
                    .fill(isSelected ? theme.surface.selected : theme.surface.raised)
            )
            .overlay(
                RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
                    .stroke(isSelected ? theme.border.strong : theme.border.default, lineWidth: theme.stroke.default)
            )
        }
        .buttonStyle(PlainButtonStyle())
    }

    // MARK: - Page 2: options

    private var optionsPage: some View {
        VStack(spacing: theme.space.s0) {
            VStack(alignment: .leading, spacing: theme.space.s10) {
                groupCaption("Timing")
                toggleRow("Timestamps", binding: $options.includeTimestamps, isEnabled: hasTimingData)
                toggleRow("Deltas", binding: $options.includeDeltas, isEnabled: hasTimingData)
                toggleRow("Token usage", binding: $options.includeTokenUsage, isEnabled: hasTimingData)
                if !hasTimingData, hydrated == nil {
                    SettingsSpinner()
                } else if !hasTimingData {
                    footnote("No timing data captured for this conversation.")
                }

                groupCaption("Content")
                    .padding(.top, theme.space.s6)
                toggleRow("Thinking", binding: $options.includeThinking, isEnabled: hasThinking)
                if !hasThinking, hydrated != nil {
                    footnote("No thinking captured for this conversation.")
                }
                toggleRow("Diagnostics", binding: $options.includeDiagnostics, isEnabled: true)
            }

            Spacer(minLength: 0)

            SettingsSheetFooter(
                primary: .init(label: "Export", isEnabled: selectedFormat != nil) {
                    options.saveAsLast()
                    if let selectedFormat {
                        onExport(selectedFormat, options)
                    }
                },
                secondary: .init(label: "Back") {
                    navigate(to: .format, direction: .backward)
                },
                embedded: true
            )
        }
        .frame(width: contentWidth, height: pageHeight)
    }

    private func groupCaption(_ label: LocalizedStringKey) -> some View {
        Text(label, bundle: .module)
            .textStyle(.caption, weight: 600)
            .foregroundColor(theme.text.secondary)
    }

    private func footnote(_ text: LocalizedStringKey) -> some View {
        Text(text, bundle: .module)
            .textStyle(.footnote)
            .foregroundColor(theme.text.tertiary)
            .padding(.top, theme.space.s2)
    }

    private func toggleRow(_ label: LocalizedStringKey, binding: Binding<Bool>, isEnabled: Bool) -> some View {
        HStack {
            Text(label, bundle: .module)
                .textStyle(.bodySmall)
                .foregroundColor(isEnabled ? theme.text.primary : theme.text.tertiary)
            Spacer()
            Toggle("", isOn: binding)
                .labelsHidden()
                .settingsSwitch()
                .disabled(!isEnabled)
        }
    }
}
