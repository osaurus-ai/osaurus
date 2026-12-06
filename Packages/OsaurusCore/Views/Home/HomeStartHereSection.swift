//
//  HomeStartHereSection.swift
//  osaurus
//
//  Home ▸ Start here: the interview, then Set Up an Agent, a Workflow and
//  a Space, as a row of cards. Someone who already has agents, workflows
//  or spaces sees Go to Your Agents (and the rest) in their place. The
//  cards come from lessons-index.json.
//

import SwiftUI

struct HomeStartHereSection: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject var runner = LessonRunner.shared

    var body: some View {
        let quests = runner.catalog.index.startHere
        if !quests.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                HomeSectionHeader(title: L("Start here"))
                WorkflowCardGrid(items: quests, maximumColumns: 4) { quest in
                    HomeQuestCard(quest: quest, state: runner.questState(quest)) { open(quest) }
                }
            }
            .onAppear { runner.refresh() }
        }
    }

    private func open(_ quest: LessonQuest) {
        if case .interview = quest.opens, runner.progress.interviewCompletedAt != nil {
            runner.openOverview()
            return
        }
        runner.open(quest: quest)
    }
}

private struct HomeQuestCard: View {
    @Environment(\.theme) private var theme
    let quest: LessonQuest
    let state: LessonRunner.QuestState
    let onOpen: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            HStack(spacing: theme.space.s6) {
                Image(systemName: quest.icon)
                    .glyphSize(.body, weight: .semibold)
                    .foregroundStyle(theme.text.secondary)
                Spacer(minLength: theme.space.s0)
                if state.isDone {
                    Image(systemName: "checkmark.circle.fill")
                        .glyphSize(.caption, weight: .semibold)
                        .foregroundStyle(theme.status.success.foreground)
                } else if state.isShortcut {
                    Image(systemName: "arrow.right")
                        .font(SettingsFont.glyphSmall)
                        .foregroundStyle(isHovered ? theme.text.secondary : theme.text.tertiary)
                }
            }
            .accessibilityHidden(true)
            Text(verbatim: state.title)
                .textStyle(.body, weight: 500)
                .foregroundStyle(theme.text.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: state.detail)
                .font(SettingsFont.footnote)
                .foregroundStyle(theme.text.secondary)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(theme.space.s12)
        .frame(maxWidth: .infinity, minHeight: theme.space.s64 + theme.space.s32, maxHeight: .infinity, alignment: .topLeading)
        .settingsChrome(isHovered ? .cardHover : .card)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
        .pointingHandCursor()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(state.isDone ? Text(L("Done")) : Text(verbatim: ""))
        .accessibilityAction { onOpen() }
    }
}
