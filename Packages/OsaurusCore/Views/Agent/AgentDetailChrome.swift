//
//  AgentDetailChrome.swift
//  osaurus
//
//  Shared chrome for the agent and workspace *detail* surfaces:
//  `AgentHeaderAvatar` fills `SettingsPageHeader(leading:)`,
//  `AgentDetailIdentityLabel` is the avatar + name block for rows, and
//  `AgentSwitcherPopover` jumps between agents.
//
//  Sheet-specific chrome (headers, footers, button styles, text fields) lives
//  in `DesignSystem/SettingsSheet.swift`; this file is for the persistent detail panes.
//

import SwiftUI

// MARK: - Detail Header Avatar

/// The `leading:` avatar of an agent, remote agent or workspace detail
/// header. With `onSwitch`, it's a button with a chevron that opens a
/// switcher.
struct AgentHeaderAvatar: View {
    @Environment(\.theme) private var theme

    let mascotId: String?
    let name: String
    let tint: Color
    var customImageURL: URL? = nil
    var showsRemoteGlyph: Bool = false
    var switchHelp: String = "Switch agent"
    var onSwitch: (() -> Void)? = nil

    var body: some View {
        if let onSwitch {
            Button(action: onSwitch) {
                HStack(spacing: theme.space.s4) {
                    avatar
                    Image(systemName: "chevron.down")
                        .glyphSize(.tiny, weight: .semibold)
                        .foregroundColor(theme.text.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .settingsHelp(switchHelp)
            .settingsAccessibilityLabel(switchHelp)
        } else {
            avatar
        }
    }

    /// Sized against the header's title and description, not the design
    /// library's avatar size, which is for chat and list rows.
    private var avatar: some View {
        AgentAvatarView(
            mascotId: mascotId,
            name: name,
            tint: tint,
            diameter: 48,
            customImageURL: customImageURL,
            monogramFontSize: 20,
            borderWidth: 1.5,
            followsLibrarySize: false
        )
        .overlay(alignment: .bottomTrailing) {
            if showsRemoteGlyph {
                RemoteAvatarBadge(glyphSize: 10, padding: 4)
                    .offset(x: 2, y: 2)
            }
        }
        .animation(theme.motion.springAnimation, value: name)
        .animation(theme.motion.springAnimation, value: mascotId)
    }
}

/// Small "this is a remote agent" antenna badge, designed to overlay the
/// bottom-trailing corner of an avatar. Matches the decoration on the remote
/// grid card so remote agents read the same way everywhere (header, switcher
/// rows, grid). The ring blends the badge into whatever surface hosts it.
struct RemoteAvatarBadge: View {
    @Environment(\.theme) private var theme

    var glyphSize: CGFloat = 8
    var padding: CGFloat = 3
    /// Color of the 1.5pt ring around the badge — pass the host surface color
    /// (card vs. header background) so the badge reads as floating above it.
    var ringColor: Color? = nil

    var body: some View {
        Image(systemName: "antenna.radiowaves.left.and.right")
            .glyphSize(points: glyphSize, weight: .bold)
            .foregroundColor(theme.action.primary.default.foreground)
            .padding(padding)
            .background(Circle().fill(theme.action.primary.default.background))
            .overlay(Circle().strokeBorder(ringColor ?? theme.surface.raised, lineWidth: theme.stroke.default))
    }
}

/// Avatar + name (+ optional subtitle + optional switcher chevron) block used
/// inside the header's identity slot. Local wraps it in the agent-switcher
/// button; remote does too, and sets `showsRemoteGlyph` so the avatar carries
/// the antenna decoration instead of a free-floating "Remote" pill.
struct AgentDetailIdentityLabel: View {
    @Environment(\.theme) private var theme

    let mascotId: String?
    let name: String
    let tint: Color
    var subtitle: String? = nil
    var showsChevron: Bool = false
    var customImageURL: URL? = nil
    var diameter: CGFloat = 28
    var monogramFontSize: CGFloat = 13
    var maxWidth: CGFloat? = 260
    /// Overlays the small antenna badge on the avatar to mark a remote agent.
    var showsRemoteGlyph: Bool = false
    /// Surface color the avatar sits on, used for the remote badge ring so it
    /// blends with the header (`secondaryBackground`) vs. a card row.
    var glyphRingColor: Color? = nil

    var body: some View {
        HStack(spacing: theme.space.s10) {
            AgentAvatarView(
                mascotId: mascotId,
                name: name,
                tint: tint,
                diameter: diameter,
                customImageURL: customImageURL,
                monogramFontSize: monogramFontSize,
                borderWidth: 1.5
            )
            .overlay(alignment: .bottomTrailing) {
                if showsRemoteGlyph {
                    RemoteAvatarBadge(
                        glyphSize: max(6, diameter * 0.26),
                        padding: max(2, diameter * 0.085),
                        ringColor: glyphRingColor
                    )
                    .offset(x: 2, y: 2)
                }
            }
            .animation(theme.motion.springAnimation, value: name)
            .animation(theme.motion.springAnimation, value: mascotId)

            VStack(alignment: .leading, spacing: theme.space.s2) {
                HStack(spacing: theme.space.s6) {
                    Text(name.isEmpty ? L("Untitled Agent") : name)
                        .font(SettingsFont.sectionTitle)
                        .foregroundColor(theme.text.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if showsChevron {
                        Image(systemName: "chevron.down")
                            .glyphSize(.tiny, weight: .semibold)
                            .foregroundColor(theme.text.tertiary)
                    }
                }
                if let subtitle,
                    !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    Text(subtitle)
                        .font(SettingsFont.rowDescription)
                        .foregroundColor(theme.text.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
        }
    }
}

// MARK: - Agent Switcher Popover

/// Shared "Switch Agent" popover surfaced from the identity block of BOTH
/// detail headers. Lists every local (non-built-in) agent and every paired
/// remote agent so the user can jump between them without going back to the
/// grid. The host header owns the `isPresented` binding and performs the
/// actual navigation; this view only renders rows and reports taps.
struct AgentSwitcherPopover: View {
    let localAgents: [Agent]
    let remoteAgents: [RemoteAgent]
    /// Marked with a checkmark when the popover is shown from that agent's own
    /// detail view. At most one of these is non-nil in practice.
    let currentLocalAgentId: UUID?
    let currentRemoteAgentId: UUID?
    let onSelectLocal: (Agent) -> Void
    let onSelectRemote: (RemoteAgent) -> Void
    let onDismiss: () -> Void

    private var totalCount: Int { localAgents.count + remoteAgents.count }

    var body: some View {
        AgentPickerPanel(title: "Switch Agent", count: totalCount) {
            ForEach(localAgents, id: \.id) { agent in
                AgentPickerRow(
                    name: agent.name,
                    subtitle: agent.displayDescription,
                    art: .agent(mascotId: agent.avatar, customImageURL: agent.customAvatarURL),
                    isSelected: agent.id == currentLocalAgentId
                ) { pick(isCurrent: agent.id == currentLocalAgentId) { onSelectLocal(agent) } }
            }

            if !remoteAgents.isEmpty {
                // Only label the remote group when local agents are also
                // present; otherwise the title already says it all.
                if !localAgents.isEmpty {
                    AgentPickerSectionLabel(title: "Remote", icon: "antenna.radiowaves.left.and.right")
                }
                ForEach(remoteAgents, id: \.id) { agent in
                    AgentPickerRow(
                        name: agent.name,
                        subtitle: agent.description,
                        art: .agent(mascotId: agent.avatar, customImageURL: nil),
                        isRemote: true,
                        isSelected: agent.id == currentRemoteAgentId
                    ) { pick(isCurrent: agent.id == currentRemoteAgentId) { onSelectRemote(agent) } }
                }
            }
        }
    }

    /// Tapping the agent the popover was opened from just dismisses.
    private func pick(isCurrent: Bool, select: () -> Void) {
        if isCurrent { onDismiss() } else { select() }
    }
}
