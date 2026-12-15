//
//  CreationLanding.swift
//  osaurus
//
//  The opening of a page that makes something from a description (New
//  Workflow, New Agent): the question as the title, the message box under
//  it, a row of ideas ending in How it works, and quieter ways to start at
//  the foot. Both pages build from these parts and spacings, so they read
//  as one kind of page.
//

import SwiftUI

enum CreationLandingLayout {
    /// The title to the message box.
    static func titleGap(_ theme: any ThemeProtocol) -> CGFloat { theme.space.s24 }
    /// Between the rows under the title: a notice, the message box, the
    /// ideas.
    static func rowGap(_ theme: any ThemeProtocol) -> CGFloat { theme.space.s16 }
    /// The opening to what follows it (ready-made cards, the footer).
    static func sectionGap(_ theme: any ThemeProtocol) -> CGFloat { theme.space.s40 }
    static func howItWorksWidth(_ theme: any ThemeProtocol) -> CGFloat {
        WorkflowAutomatePopover.width + theme.space.s64
    }
}

extension View {
    /// The landing's column: the main page column's width and side insets,
    /// less `inset` the container already keeps from the page's edge.
    func creationLandingColumn(_ theme: any ThemeProtocol, within inset: CGFloat = 0) -> some View {
        frame(maxWidth: MainPageLayout.contentWidth)
            .padding(.horizontal, max(0, MainPageLayout.horizontalInset(theme) - inset))
            .frame(maxWidth: .infinity)
    }
}

/// The page's question, centered over the message box.
struct CreationLandingTitle: View {
    /// Already localized.
    let title: String
    @Environment(\.theme) private var theme

    var body: some View {
        Text(verbatim: title)
            .textStyle(.title)
            .foregroundStyle(theme.text.primary)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity)
    }
}

/// A starting point under the message box. Picking one puts its words in
/// the box to finish; it never sends by itself.
struct CreationLandingIdea: Identifiable {
    /// Already localized.
    let label: String
    let icon: String
    /// Already localized. The tooltip.
    let help: String
    let action: () -> Void
    var id: String { label }
}

/// The ideas under the message box, then How it works.
struct CreationLandingIdeas<HowItWorks: View>: View {
    let ideas: [CreationLandingIdea]
    var howItWorksAnchor: String? = nil
    @ViewBuilder let howItWorks: () -> HowItWorks

    @Environment(\.theme) private var theme
    @State private var showsHowItWorks = false

    var body: some View {
        FlowLayout(spacing: theme.space.s8, alignment: .center) {
            ForEach(ideas) { idea in
                FilterChip(idea.label, icon: idea.icon, isSelected: false, help: idea.help, action: idea.action)
                    .accessibilityHint(Text("Puts this in the message box to finish and send.", bundle: .module))
            }
            SettingsButton(.tertiary, "How it works", icon: "info.circle", size: .extraSmall) {
                showsHowItWorks.toggle()
            }
            .popover(isPresented: $showsHowItWorks, arrowEdge: .bottom) { howItWorks() }
            .settingsLandingAnchor(howItWorksAnchor)
        }
    }
}

/// How it works: what happens after you describe it, anything the page
/// adds in the middle, and a closing note.
struct CreationHowItWorks<Middle: View>: View {
    /// Already localized.
    let summary: String
    /// Already localized.
    var footnote: String? = nil
    @ViewBuilder var middle: () -> Middle

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            Text("How it works", bundle: .module)
                .font(SettingsFont.sectionTitle)
                .foregroundStyle(theme.text.primary)
            Text(verbatim: summary)
                .font(SettingsFont.rowDescription)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            middle()
            if let footnote {
                Text(verbatim: footnote)
                    .font(SettingsFont.footnote)
                    .foregroundStyle(theme.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(theme.space.s16)
        .frame(width: CreationLandingLayout.howItWorksWidth(theme))
    }
}

extension CreationHowItWorks where Middle == EmptyView {
    init(summary: String, footnote: String? = nil) {
        self.init(summary: summary, footnote: footnote, middle: { EmptyView() })
    }
}

/// The quieter ways to start, at the foot of the page.
struct CreationLandingFooter<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.s16) { content() }
    }
}
