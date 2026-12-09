//
//  EncryptedChatExplainer.swift
//  osaurus
//
//  The lock badge and hover card for end-to-end encrypted models, shared by
//  the chat model picker, the Cloud browser and the composer. The copy is for
//  people who have never heard of an enclave; `docs/PRIVACY_FILTER.md`
//  (Encrypted Models) has the technical version.
//

import SwiftUI

enum EncryptedChatCopy {
    static var badge: String { L("Encrypted") }
    static var title: String { L("End-to-End Encrypted") }
    static var body: String {
        L("Your messages are encrypted on this Mac and processed securely by this model. Neither Osaurus nor the model provider can read them.")
    }
    static var footnote: String {
        L("Osaurus still sees that a message was sent and how large it was, to bill credits.")
    }
    static var fallbackTitle: String { L("Last message was sent without encryption") }
    static var fallbackBody: String {
        L("The sealed computer couldn't be reached, so your last message went the normal way, through the full Privacy Filter. The next message tries encryption again.")
    }
}

/// "Encrypted" capsule for rows that list models.
struct EncryptedChatBadge: View {
    var body: some View {
        StatusChip(EncryptedChatCopy.badge, tone: .success, icon: "lock.fill")
            .accessibilityLabel(EncryptedChatCopy.badge)
    }
}

/// The hover card. `policyLine` names how the Privacy Filter treats these
/// turns; `onOpenSettings` adds a link to the setting.
struct EncryptedChatExplainerCard: View {
    var fellBack = false
    var policyLine: String? = nil
    var onOpenSettings: (() -> Void)? = nil
    @Environment(\.theme) private var theme

    static let width: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(spacing: theme.space.s8) {
                Image(systemName: fellBack ? "lock.open.fill" : "lock.fill")
                    .glyphSize(.body, weight: .semibold)
                    .foregroundStyle(fellBack ? theme.status.warning.foreground : theme.status.success.foreground)
                    .accessibilityHidden(true)
                Text(verbatim: fellBack ? EncryptedChatCopy.fallbackTitle : EncryptedChatCopy.title)
                    .catalogTypography(.heading, theme: theme, fallback: SettingsFont.sectionTitle)
                    .foregroundColor(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: fellBack ? EncryptedChatCopy.fallbackBody : EncryptedChatCopy.body)
                .textStyle(.bodySmall)
                .foregroundColor(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !fellBack || policyLine != nil {
                VStack(alignment: .leading, spacing: theme.space.s4) {
                    if !fellBack {
                        Text(verbatim: EncryptedChatCopy.footnote)
                    }
                    if let policyLine {
                        Text(verbatim: policyLine)
                    }
                }
                .textStyle(.caption)
                .foregroundColor(theme.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            }
            if let onOpenSettings {
                SettingsButton(.secondary, "Privacy Settings…", size: .compact, action: onOpenSettings)
                    .padding(.top, theme.space.s4)
            }
        }
        .padding(theme.space.s16)
        .frame(width: Self.width, alignment: .leading)
        .background(theme.surface.canvas)
        .accessibilityElement(children: .contain)
    }
}
