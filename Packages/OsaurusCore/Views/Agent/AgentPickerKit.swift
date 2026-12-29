//
//  AgentPickerKit.swift
//  osaurus
//
//  The one look for choosing an agent from a popover: the automation
//  editor's agent field, the agent page's Switch Agent menu, and the
//  delegation pool's Add lists all build from these pieces, so every
//  picker shows the same avatar, type, hover and selection.
//

import SwiftUI

// MARK: - Avatar

/// What a picker entry shows in its avatar slot.
enum AgentPickerAvatarArt {
    /// A local or paired agent's own avatar (custom image, mascot, or
    /// monogram).
    case agent(mascotId: String?, customImageURL: URL?)
    /// A symbol on the name's colour wash, for entries that are not one of
    /// this Mac's agents ("Default", a teammate's shared agent).
    case symbol(String)
}

/// The avatar of a picker entry, with the remote antenna or a presence dot
/// pinned to its corner.
struct AgentPickerAvatar: View {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var enabled

    let name: String
    let art: AgentPickerAvatarArt
    var isRemote: Bool = false
    var presence: WorkspaceRosterStore.Presence? = nil
    var presenceHelp: String? = nil
    var diameter: CGFloat = AgentPickerRow.avatarDiameter

    var body: some View {
        artwork
            .overlay(alignment: .bottomTrailing) {
                if isRemote {
                    RemoteAvatarBadge(glyphSize: 6, padding: 2)
                        .offset(x: theme.space.s2, y: theme.space.s2)
                } else if let presence {
                    Circle()
                        .fill(presence.agentPickerIndicatorColor(theme: theme, enabled: enabled))
                        .frame(width: theme.space.s8, height: theme.space.s8)
                        .overlay(Circle().strokeBorder(theme.surface.raised, lineWidth: theme.stroke.knockout))
                        .offset(x: theme.space.s2, y: theme.space.s2)
                        .help(presenceHelp ?? "")
                }
            }
    }

    @ViewBuilder
    private var artwork: some View {
        switch art {
        case .agent(let mascotId, let customImageURL):
            AgentAvatarView(
                mascotId: mascotId,
                name: name,
                tint: theme.dataInk(seed: name),
                diameter: diameter,
                customImageURL: customImageURL,
                monogramFontSize: diameter * 0.45,
                borderWidth: theme.stroke.default,
                followsLibrarySize: false
            )
        case .symbol(let symbol):
            Image(systemName: symbol)
                .glyphSize(points: diameter * 0.45, weight: .medium)
                .foregroundColor(theme.dataInk(seed: name))
                .frame(width: diameter, height: diameter)
                .background(Circle().fill(theme.dataWash(seed: name)))
        }
    }
}

// MARK: - Row

/// One agent in a picker: avatar, name, one-line description, and a
/// trailing checkmark (the current choice) or plus (adds to a list).
struct AgentPickerRow: View {
    @Environment(\.theme) private var theme

    enum Trailing {
        /// A checkmark while `isSelected`.
        case checkmark
        /// A plus: the row adds this agent to a list.
        case add
    }

    static let avatarDiameter: CGFloat = 28

    /// Verbatim (user data).
    let name: String
    /// Verbatim, one line.
    var subtitle: String? = nil
    let art: AgentPickerAvatarArt
    var isRemote: Bool = false
    var presence: WorkspaceRosterStore.Presence? = nil
    var presenceHelp: String? = nil
    var isSelected: Bool = false
    var trailing: Trailing = .checkmark
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: theme.space.s10) {
                AgentPickerAvatar(
                    name: name, art: art, isRemote: isRemote, presence: presence, presenceHelp: presenceHelp
                )
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(verbatim: name.isEmpty ? L("Untitled Agent") : name)
                        .agentPickerFont(SettingsFont.compactLabel, property: "label")
                        .agentPickerInk("foreground", fallback: theme.text.primary)
                        .lineLimit(1)
                    if let subtitle, !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(verbatim: subtitle)
                            .agentPickerFont(SettingsFont.footnote, property: "text")
                            .agentPickerInk("secondary", fallback: theme.text.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: theme.space.s8)
                trailingMark
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .agentPickerRowLayout(horizontal: theme.space.s8, vertical: theme.space.s6, selected: isSelected)
        }
        .agentPickerButtonStyle()
        .pointingHandCursor()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var trailingMark: some View {
        switch trailing {
        case .checkmark:
            if isSelected {
                Image(systemName: "checkmark")
                    .glyphSize(.caption, weight: .semibold)
                    .agentPickerInk("accent", fallback: theme.text.link)
            }
        case .add:
            Image(systemName: "plus.circle.fill")
                .glyphSize(.label)
                .agentPickerInk("accent", fallback: theme.text.link)
        }
    }
}

// MARK: - Panel

/// The popover body every agent picker shares: an optional title with a
/// count, an optional search field, then the rows in a scrolling list.
struct AgentPickerPanel<Content: View>: View {
    @Environment(\.theme) private var theme

    static var width: CGFloat { 320 }
    private static var maxListHeight: CGFloat { 360 }

    var title: LocalizedStringKey? = nil
    var count: Int? = nil
    var search: Binding<String>? = nil
    var searchPlaceholder: LocalizedStringKey = "Search agents"
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s0) {
            if title != nil || search != nil {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    if let title {
                        HStack(spacing: theme.space.s6) {
                            Text(title, bundle: .module)
                                .agentPickerFont(SettingsFont.compactLabel, property: "heading")
                                .agentPickerInk("secondary", fallback: theme.text.secondary)
                            Spacer(minLength: 0)
                            if let count { CountBadge(count) }
                        }
                    }
                    if let search {
                        SearchField(text: search, placeholder: searchPlaceholder, fillsAvailableWidth: true, autofocus: true)
                    }
                }
                .padding(.horizontal, theme.space.s12)
                .padding(.top, theme.space.s12)
                .padding(.bottom, theme.space.s8)
                ThemeHairlineDivider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    content
                }
                .padding(.horizontal, theme.space.s6)
                .padding(.vertical, theme.space.s6)
            }
            .frame(maxHeight: Self.maxListHeight)
        }
        .frame(width: Self.width)
        .agentPickerSurface()
    }
}

/// A group label inside a picker list ("Workspace agents", "Remote").
struct AgentPickerSectionLabel: View {
    @Environment(\.theme) private var theme
    let title: LocalizedStringKey
    var icon: String? = nil

    var body: some View {
        HStack(spacing: theme.space.s4) {
            if let icon {
                Image(systemName: icon)
                    .glyphSize(.tiny, weight: .bold)
            }
            Text(title, bundle: .module)
                .agentPickerFont(SettingsFont.footnote, property: "heading")
        }
        .agentPickerInk("secondary", fallback: theme.text.tertiary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, theme.space.s8)
        .padding(.top, theme.space.s8)
        .padding(.bottom, theme.space.s2)
    }
}

/// One line of quiet text in place of rows (no matches, loading).
struct AgentPickerHint: View {
    @Environment(\.theme) private var theme
    let text: LocalizedStringKey

    var body: some View {
        Text(text, bundle: .module)
            .agentPickerFont(SettingsFont.rowDescription, property: "text")
            .agentPickerInk("secondary", fallback: theme.text.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, theme.space.s8)
            .padding(.vertical, theme.space.s8)
    }
}
