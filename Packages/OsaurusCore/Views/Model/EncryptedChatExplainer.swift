//
//  EncryptedChatExplainer.swift
//  osaurus
//
//  The lock badge and hover card for end-to-end encrypted models, shared by
//  the chat model picker, the Cloud browser and the composer. The copy is for
//  people who have never heard of an enclave; `docs/PRIVACY_FILTER.md`
//  (Encrypted Models) has the technical version. No copy here may claim more
//  than https://docs.osaurus.ai/cloud-encryption does.
//

import AppKit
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
    static var learnMore: String { L("How encryption works") }
    static var standardTitle: String { L("Standard Cloud") }
    static var standardBody: String {
        L("These models aren't end-to-end encrypted. Osaurus and the model provider can read what you send so the model can process it.")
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
            PickerCardTextLink(title: EncryptedChatCopy.learnMore, icon: "arrow.up.right", fillsWidth: false) {
                NSWorkspace.shared.open(OsaurusWebLinks.cloudEncryption)
            }
            .accessibilityIdentifier("encrypted-chat-learn-more")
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

/// The hover card for Osaurus Cloud models that aren't end-to-end encrypted.
struct StandardCloudExplainerCard: View {
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text(verbatim: EncryptedChatCopy.standardTitle)
                .catalogTypography(.heading, theme: theme, fallback: SettingsFont.sectionTitle)
                .foregroundColor(theme.text.primary)
            Text(verbatim: EncryptedChatCopy.standardBody)
                .textStyle(.bodySmall)
                .foregroundColor(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            PickerCardTextLink(title: EncryptedChatCopy.learnMore, icon: "arrow.up.right", fillsWidth: false) {
                NSWorkspace.shared.open(OsaurusWebLinks.cloudEncryption)
            }
        }
        .padding(theme.space.s16)
        .frame(width: EncryptedChatExplainerCard.width, alignment: .leading)
        .background(theme.surface.canvas)
        .accessibilityElement(children: .contain)
    }
}
