//
//  HomeNeedsYouSection.swift
//  osaurus
//
//  Home ▸ Needs you. Each row takes the person to where the item already
//  shows in full; Home never approves or denies anything itself.
//

import SwiftUI

struct HomeNeedsYouSection: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject private var model = HomeNeedsYouModel.shared
    @ObservedObject private var dayOne = HomeDayOneModel.shared

    @State private var expanded = false

    var body: some View {
        let rows = model.rows
        let steps = dayOne.dayOne.steps
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HomeSectionHeader(
                title: L("Needs you"), count: rows.count, label: steps.isEmpty ? nil : L("Getting started"))
            if rows.isEmpty, steps.isEmpty {
                HomeEmptyCard(
                    title: "Nothing right now",
                    message: "When an agent or workflow needs a decision from you, it shows up here first.")
            } else {
                if !rows.isEmpty { list(rows) }
                if !steps.isEmpty { stepList(steps) }
            }
        }
        .animation(theme.motion.quick, value: rows.map(\.id))
        .animation(theme.motion.quick, value: steps)
    }

    /// Below the real items, which never count them.
    private func stepList(_ steps: [HomeDayOne.Step]) -> some View {
        WorkflowRowList(items: steps) { step in
            let index = steps.firstIndex(of: step) ?? 0
            HomeDayOneRow(step: step, number: index + 1, isNext: index == 0) {
                HomeDayOneActions.perform(step, in: windowState)
            }
        }
    }

    private func list(_ rows: [HomeNeedsYouRow]) -> some View {
        let visible = HomeNeedsYouModel.visible(rows, expanded: expanded)
        return VStack(spacing: theme.space.s0) {
            TimelineView(.everyMinute) { context in
                WorkflowRowList(items: visible.shown) { row in
                    HomeNeedsYouRowView(
                        content: HomeNeedsYouModel.content(row, now: context.date, lookup: .live),
                        perform: { HomeNeedsYouActions.perform($0, in: windowState) })
                }
            }
            if visible.hidden > 0 {
                HStack {
                    WorkflowTextLink(title: L("Show all \(rows.count)")) {
                        withAnimation(theme.motion.standard) { expanded = true }
                    }
                    Spacer(minLength: theme.space.s0)
                }
                .padding(.top, theme.space.s8)
            }
        }
    }
}

struct HomeNeedsYouRowView: View {
    @Environment(\.theme) private var theme
    let content: HomeNeedsYouContent
    let perform: (HomeNeedsYouContent.Action) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            icon
                .accessibilityHidden(true)
            SettingsRowText(compact: true) {
                Text(verbatim: content.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(content.title)
            } description: {
                Text(verbatim: content.detail)
                    .foregroundStyle(content.detailIsProblem ? theme.statusInk(.error) : theme.text.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: theme.space.s8) {
                ForEach(Array(content.buttons.enumerated()), id: \.offset) { index, button in
                    SettingsButton(
                        index == 0 ? .primary : .secondary, button.title, size: .compact, verbatim: true
                    ) { perform(button.action) }
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var icon: some View {
        switch content.icon {
        case .agent(let id):
            if let agent = AgentManager.shared.agent(for: id) {
                AgentAvatarView(
                    mascotId: agent.avatar,
                    name: agent.displayName,
                    tint: theme.dataInk(seed: agent.name),
                    diameter: theme.space.s24,
                    customImageURL: agent.customAvatarURL,
                    monogramFontSize: 11,
                    borderWidth: 0)
            } else {
                symbol("person.crop.circle", tone: nil)
            }
        case .symbol(let name, let tone):
            symbol(name, tone: tone)
        }
    }

    private func symbol(_ name: String, tone: ThemeStatusKind?) -> some View {
        Image(systemName: name)
            .glyphSize(.body, weight: .medium)
            .foregroundStyle(tone.map { theme.statusInk($0) } ?? theme.text.secondary)
            .frame(width: theme.space.s24, height: theme.space.s24)
    }
}
