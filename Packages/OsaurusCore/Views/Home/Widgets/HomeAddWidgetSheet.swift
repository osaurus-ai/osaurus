//
//  HomeAddWidgetSheet.swift
//  osaurus
//
//  Home ▸ Your board ▸ Add widget: every workflow as a card to put on the
//  board, with search, sources and a sort. It stays open, so several can
//  be added in one visit; On board takes one off again.
//

import SwiftUI

struct HomeAddWidgetSheet: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    let onClose: () -> Void

    @ObservedObject private var board = HomeBoardStore.shared
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var hostedLinks = HostedWorkflowLinkStore.shared
    @ObservedObject private var overview = HomeNeedsYouModel.shared.overview

    @State private var query = ""
    @State private var source: HomeAddWidgetSource?
    @State private var sort: HomeAddWidgetSort = .recentlyRun

    static let width: CGFloat = 900
    static let height: CGFloat = 600
    static let sourcesWidth: CGFloat = 220

    private func items(now: Date) -> [HomeAddWidgetItem] {
        HomeAddWidgetModel.items(
            workflows: installed.workflows, hostedLinks: hostedLinks.links, onBoard: Set(board.entries.map(\.workflowID)),
            lastRunAt: overview.lastRunAt, automations: overview.automationFacts,
            isDrawable: { HomeWidgetModel.shared.isDrawable($0) }, now: now)
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let items = items(now: context.date)
            let source = source ?? HomeAddWidgetModel.initialSource(items)
            VStack(spacing: theme.space.s0) {
                header
                HStack(spacing: theme.space.s0) {
                    sources(items, selected: source)
                    ThemeHairlineDivider(axis: .vertical)
                    grid(HomeAddWidgetModel.shown(items, source: source, query: query, sort: sort), source: source)
                }
            }
        }
        .frame(width: Self.width, height: Self.height)
        .settingsSheetSurface()
    }

    private var header: some View {
        VStack(spacing: theme.space.s0) {
            HStack(spacing: theme.space.s16) {
                Text(verbatim: L("Add widget"))
                    .font(SettingsFont.cardTitle)
                    .foregroundStyle(theme.text.primary)
                    .accessibilityAddTraits(.isHeader)
                SearchField(text: $query, placeholder: "Search your workflows", fillsAvailableWidth: true, autofocus: true)
                SettingsButton(.primary, L("Done"), size: .compact, verbatim: true, action: onClose)
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, theme.settingsSheetInset)
            .padding(.vertical, theme.space.s12)
            .background(theme.surface.subtle)
            ThemeHairlineDivider(color: theme.border.default)
        }
    }

    private func sources(_ items: [HomeAddWidgetItem], selected: HomeAddWidgetSource) -> some View {
        let counts = HomeAddWidgetModel.counts(items, query: query)
        return VStack(alignment: .leading, spacing: theme.space.s4) {
            ForEach(HomeAddWidgetSource.allCases) { option in
                HomeAddWidgetSourceRow(
                    title: option.title, count: counts[option] ?? 0, isSelected: option == selected
                ) { source = option }
            }
            Spacer(minLength: theme.space.s0)
        }
        .padding(theme.space.s12)
        .frame(width: Self.sourcesWidth, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(theme.surface.subtle)
    }

    private func grid(_ shown: [HomeAddWidgetItem], source: HomeAddWidgetSource) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s0) {
            HStack(spacing: theme.space.s12) {
                Text(verbatim: source.title)
                    .font(SettingsFont.sectionTitle)
                    .foregroundStyle(theme.text.primary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: theme.space.s8)
                Text(verbatim: L("Sort"))
                    .font(SettingsFont.footnote)
                    .foregroundStyle(theme.text.secondary)
                AssignedBaseSegmentedPicker(
                    selection: $sort,
                    options: HomeAddWidgetSort.allCases.map { .init($0, $0.title, verbatim: true) },
                    size: .compact)
                    .fixedSize()
                    .accessibilityLabel(Text(verbatim: L("Sort")))
            }
            .padding(.horizontal, theme.space.s20)
            .padding(.top, theme.space.s16)
            .padding(.bottom, theme.space.s12)
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    if shown.isEmpty {
                        Text(verbatim: emptyText(source))
                            .textStyle(.body)
                            .foregroundStyle(theme.text.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, theme.space.s12)
                    } else {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: theme.space.s12, alignment: .top), count: 3),
                            alignment: .leading, spacing: theme.space.s12
                        ) {
                            ForEach(shown) { item in
                                HomeAddWidgetCard(item: item) { toggle(item) }
                            }
                        }
                    }
                    architectFooter
                }
                .padding(.horizontal, theme.space.s20)
                .padding(.bottom, theme.space.s20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func emptyText(_ source: HomeAddWidgetSource) -> String {
        if !query.trimmingCharacters(in: .whitespaces).isEmpty { return L("No workflow matches “\(query)”.") }
        switch source {
        case .suggested: return L("Every workflow with a widget is on your board.")
        case .onBoard: return L("Nothing on your board yet.")
        case .all: return L("No workflows yet.")
        }
    }

    private var architectFooter: some View {
        HStack(spacing: theme.space.s12) {
            Text(verbatim: L("Want one that does not exist? Describe it to the Architect."))
                .textStyle(.body)
                .foregroundStyle(theme.text.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: theme.space.s8)
            SettingsButton(.secondary, L("New workflow"), size: .compact, verbatim: true) {
                onClose()
                windowState.showNewWorkflow()
            }
            .fixedSize()
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .settingsChrome(.card)
    }

    private func toggle(_ item: HomeAddWidgetItem) {
        withAnimation(theme.motion.quick) {
            if item.isOnBoard {
                board.remove(item.id)
            } else {
                board.add(item.id, size: item.size)
            }
        }
    }
}

private struct HomeAddWidgetSourceRow: View {
    @Environment(\.theme) private var theme
    let title: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: theme.space.s8) {
                Text(verbatim: title)
                    .textStyle(.body, weight: isSelected ? 600 : nil)
                    .foregroundStyle(theme.text.primary)
                Spacer(minLength: theme.space.s8)
                Text(verbatim: count.formatted(.number))
                    .textStyle(.caption, monospacedDigit: true)
                    .foregroundStyle(theme.text.secondary)
            }
            .padding(.horizontal, theme.space.s12)
            .padding(.vertical, theme.space.s8)
            .contentShape(Rectangle())
            .settingsChrome(isSelected ? .selected : hovering ? .hover : nil)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct HomeAddWidgetCard: View {
    @Environment(\.theme) private var theme
    let item: HomeAddWidgetItem
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                Text(verbatim: item.title)
                    .textStyle(.body, weight: 600)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(item.title)
                Spacer(minLength: theme.space.s4)
                StatusChip(item.kind.title, tone: .neutral)
            }
            Text(verbatim: item.line)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(1)
            Group {
                if item.isOnBoard {
                    SettingsButton(
                        .secondary, L("On board"), icon: "checkmark", size: .compact, verbatim: true,
                        help: L("Remove \(item.title) from your board"), action: onToggle)
                } else {
                    SettingsButton(.secondary, L("Add"), icon: "plus", size: .compact, verbatim: true, action: onToggle)
                        .accessibilityLabel(Text(verbatim: L("Add \(item.title) to your board")))
                }
            }
            .fixedSize()
            .padding(.top, theme.space.s4)
        }
        .padding(theme.space.s12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .settingsChrome(.card)
        .accessibilityElement(children: .contain)
    }
}
