//
//  HomeActivitySection.swift
//  osaurus
//
//  Home ▸ Since you were last here. Each row: a time, the workflow's
//  initial, one sentence that starts with its bold name, a text tag, and
//  one link. The tag always says the status in words.
//

import SwiftUI

struct HomeActivitySection: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject private var model = HomeActivityModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HomeSectionHeader(title: L("Since you were last here")) {
                WorkflowTextLink(title: L("All activity")) { windowState.showWorkflowsActivity(.init()) }
            }
            TimelineView(.everyMinute) { context in
                let rows = HomeActivityModel.rows(
                    model.inputs, since: HomeLastVisitStore.windowStart(now: context.date), now: context.date)
                if rows.isEmpty {
                    HomeEmptyCard(
                        title: "Nothing yet",
                        message: "What your agents and workflows do shows up here. Nothing runs until you say so.")
                } else {
                    WorkflowRowList(items: rows) { row in
                        HomeActivityRowView(row: row, now: context.date) {
                            HomeActivityActions.perform(row.action, in: windowState)
                        }
                    }
                }
            }
        }
        .settingsLandingAnchor("home.section.sinceLastHere")
    }
}

struct HomeActivityRowView: View {
    @Environment(\.theme) private var theme
    let row: HomeActivityRow
    let now: Date
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            Text(verbatim: HomeActivityModel.timeLabel(row.date, now: now))
                .font(SettingsFont.caption)
                .foregroundStyle(theme.text.tertiary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: theme.space.s48, alignment: .leading)
            tile
                .accessibilityHidden(true)
            Text(sentence)
                .font(SettingsFont.rowDescription)
                .foregroundStyle(theme.text.primary)
                .lineLimit(2)
                .help(row.sentence)
                .frame(maxWidth: .infinity, alignment: .leading)
            StatusChip(tag.text, tone: tag.tone)
            WorkflowTextLink(title: linkTitle, action: action)
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s10)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var tile: some View {
        if row.name.isEmpty {
            Image(systemName: "bell")
                .glyphSize(.label, weight: .medium)
                .foregroundStyle(theme.text.secondary)
                .frame(width: theme.space.s24, height: theme.space.s24)
        } else {
            AgentAvatarView(
                mascotId: nil, name: row.name, tint: theme.dataInk(seed: row.name), diameter: theme.space.s24,
                monogramFontSize: 11, borderWidth: 0)
        }
    }

    /// The sentence with its leading name in bold.
    private var sentence: AttributedString {
        var text = AttributedString(row.sentence)
        if !row.name.isEmpty, let range = text.range(of: row.name) {
            text[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return text
    }

    private var tag: (text: String, tone: StatusChip.Tone) {
        switch row.kind {
        case .running: return (L("Running"), .info)
        case .done: return (L("Done"), .neutral)
        case .failed: return (L("Failed"), .warning)
        case .notice: return (L("New"), .success)
        case .upNext: return (L("Up next"), .neutral)
        }
    }

    private var linkTitle: String {
        switch row.kind {
        case .running: return L("Watch")
        case .done, .failed, .notice: return L("Open")
        case .upNext: return L("Run now")
        }
    }
}
