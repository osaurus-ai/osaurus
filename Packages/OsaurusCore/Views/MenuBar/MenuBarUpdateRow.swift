//
//  MenuBarUpdateRow.swift
//  osaurus
//
//  The menu bar's Updates: messages and notices that don't block a run (an
//  agent's `notify`, a channel message, a teammate starting a conversation
//  with a shared agent). Opening one, or dismissing it, retracts it, the
//  same as clicking or swiping away its desktop notification.
//

import SwiftUI

struct MenuBarUpdatesSection: View {
    let items: [AttentionItem]
    var center: AttentionCenter = .shared

    @Environment(\.theme) private var theme
    @State private var showsAll = false

    static let collapsedLimit = 5

    private var visible: [AttentionItem] {
        showsAll ? items : Array(items.prefix(Self.collapsedLimit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            MenuBarSectionHeader(title: "Updates", badge: items.count) {
                SettingsButton(.tertiary, "Clear", size: .compact, action: clearAll)
                    .accessibilityIdentifier("menubar-updates-clear")
            }
            VStack(spacing: theme.space.s2) {
                ForEach(visible) { item in
                    MenuBarUpdateRow(item: item, center: center)
                }
            }
            if !showsAll, items.count > Self.collapsedLimit {
                SettingsButton(
                    .tertiary,
                    L("Show \(items.count - Self.collapsedLimit) More"),
                    size: .compact,
                    verbatim: true
                ) { showsAll = true }
            }
        }
    }

    private func clearAll() {
        for item in items { center.retract(id: item.id) }
    }
}

struct MenuBarUpdateRow: View {
    let item: AttentionItem
    var center: AttentionCenter = .shared

    @Environment(\.theme) private var theme
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: theme.space.s10) {
            leading
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: item.title)
                    .font(SettingsFont.smallLabel)
                    .foregroundColor(theme.text.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !item.body.isEmpty {
                    Text(verbatim: item.body)
                        .font(SettingsFont.caption)
                        .foregroundColor(theme.text.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.horizontal, theme.space.s8)
        .padding(.vertical, theme.space.s6)
        .settingsChrome(isHovered ? .hover : nil)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text(localized: "Dismiss"), dismiss)
    }

    @ViewBuilder
    private var leading: some View {
        if let requester = item.requester, ParticipantAvatar.isPerson(requester) {
            ParticipantAvatar(requester, diameter: MenuBarInboxCard.avatarSide, followsLibrarySize: false)
        } else {
            SettingsIconTile(icon: ApprovalPresentation.icon(for: item.kind), size: MenuBarInboxCard.avatarSide)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if isHovered {
            SettingsIconButton("xmark", help: "Dismiss", size: .extraExtraSmall, action: dismiss)
                .accessibilityIdentifier("menubar-update-dismiss")
        } else {
            Text(verbatim: item.menuBarAge)
                .font(SettingsFont.footnote)
                .foregroundColor(theme.text.tertiary)
        }
    }

    private func open() {
        let item = item
        let center = center
        AppDelegate.shared?.performFromMenuBar {
            AttentionOpener.open(item)
            center.retract(id: item.id)
        }
    }

    private func dismiss() {
        center.retract(id: item.id)
    }
}
