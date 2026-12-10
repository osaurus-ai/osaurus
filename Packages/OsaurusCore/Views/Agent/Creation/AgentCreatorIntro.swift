//
//  AgentCreatorIntro.swift
//  osaurus
//
//  What a New Agent chat shows before anything is drafted: one question
//  above the message box, and a few starting points and a way to fill the
//  agent in by hand below it. The agent card stays hidden until there is
//  something to put on it.
//

import SwiftUI

/// The three stages of making an agent, shown above the agent card.
enum AgentCreationStage: Int, CaseIterable, Comparable, Identifiable {
    case describe, shape, create

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .describe: return L("Describe")
        case .shape: return L("Shape")
        case .create: return L("Create")
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Describe until the person has said something or the draft has
    /// something in it; Shape while Osaurus is still working or the draft
    /// can't be created yet; Create once it is idle and ready.
    static func current(isDrafted: Bool, hasStarted: Bool, isBusy: Bool, canCreate: Bool) -> Self {
        if !isDrafted, !hasStarted { return .describe }
        return canCreate && !isBusy ? .create : .shape
    }
}

/// Above the message box: the question, and what's missing when no model
/// can draft.
struct AgentCreatorIntroLead: View {
    /// A model can answer, so Osaurus can draft.
    let canDraft: Bool
    let onChooseModel: () -> Void

    @Environment(\.theme) private var theme

    /// What the message box suggests while it is empty.
    static var placeholderIdeas: [String] {
        [
            L("An agent that plans my week and keeps my to-do list tidy…"),
            L("A helper that sorts my receipts and tracks what I spend each month…"),
            L("A cooking helper that plans meals from what's in my fridge…"),
            L("A travel planner that builds trips around my budget…"),
        ]
    }

    var body: some View {
        VStack(spacing: CreationLandingLayout.rowGap(theme)) {
            CreationLandingTitle(title: L("What should your new agent do?"))
            if !canDraft {
                noModelNotice
                    .padding(.top, CreationLandingLayout.titleGap(theme) - CreationLandingLayout.rowGap(theme))
            }
        }
    }

    private var noModelNotice: some View {
        ComposerNoticeRow(tone: theme.status.warning, alignment: .firstTextBaseline) {
            Image(systemName: "cpu")
                .glyphSize(.caption, weight: .semibold)
                .foregroundColor(theme.status.warning.foreground)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s6) {
                Text("No model is set up yet, so Osaurus can't draft with you.", bundle: .module)
                    .textStyle(.caption, weight: 600)
                    .foregroundColor(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Choose one, or fill the agent in yourself below.", bundle: .module)
                    .textStyle(.caption)
                    .foregroundColor(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                SettingsButton(.secondary, L("Choose a Model"), icon: "cpu", size: .small, verbatim: true, action: onChooseModel)
            }
        }
    }
}

/// Below the message box: ideas to start from with How it works, then
/// filling it in by hand.
struct AgentCreatorIntroTrail: View {
    /// A model can answer, so Osaurus can draft.
    let canDraft: Bool
    /// Puts an idea's sentence in the message box to finish and send.
    let onIdea: (String) -> Void
    /// Shows the agent card to fill in by hand.
    let onFillIn: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: CreationLandingLayout.sectionGap(theme)) {
            CreationLandingIdeas(ideas: canDraft ? ideas : []) {
                CreationHowItWorks(
                    summary: L(
                        "Say what the agent should do in your own words. Osaurus asks only what it needs and fills in the agent's card beside the chat: its name, instructions, tools and model."
                    ),
                    footnote: L(
                        "Change any part of the card yourself. Nothing is saved until you click Create Agent, and you can change anything later in the agent's settings."
                    ))
            }
            CreationLandingFooter {
                WorkflowTextLink(title: L("Fill it in yourself instead"), icon: "square.and.pencil", action: onFillIn)
            }
        }
    }

    /// Jobs people give an agent, each a sentence to finish, like New
    /// Workflow's ideas.
    private var ideas: [CreationLandingIdea] {
        [
            idea(L("Plan my week"), icon: "calendar", brief: L("An agent that plans my week and keeps my to-do list tidy")),
            idea(
                L("Write friendly emails"), icon: "envelope",
                brief: L("A writing partner that turns my notes into friendly, clear emails")),
            idea(
                L("Research a topic"), icon: "magnifyingglass",
                brief: L("A researcher that digs into a topic, weighs the sources, and sums up what it finds")),
            idea(
                L("Help with code"), icon: "chevron.left.forwardslash.chevron.right",
                brief: L("A coding helper that explains code and fixes bugs in my projects")),
            idea(L("Quiz me"), icon: "graduationcap", brief: L("A study buddy that quizzes me on what I'm learning")),
        ]
    }

    private func idea(_ label: String, icon: String, brief: String) -> CreationLandingIdea {
        CreationLandingIdea(label: label, icon: icon, help: brief) { onIdea(brief) }
    }
}
