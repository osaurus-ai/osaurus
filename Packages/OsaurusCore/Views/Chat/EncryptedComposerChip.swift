//
//  EncryptedComposerChip.swift
//  osaurus
//
//  Composer pill shown while the selected model's turns go end-to-end
//  encrypted. Hovering explains it in plain words; a click keeps the card
//  open so its Privacy Settings link can be reached. After a turn falls back
//  to the normal route it says so until a turn completes encrypted again.
//

import SwiftUI

struct EncryptedComposerChip: View {
    /// The enclave-side model of the selected model's encrypted route.
    let upstreamModel: String?

    @Environment(\.theme) private var theme
    @Environment(\.privacyComposerContext) private var context
    @ObservedObject private var verification = TEEVerificationCenter.shared
    @State private var configuration = PrivacyFilterStore.snapshot()
    @State private var pinned = false

    private var fellBack: Bool {
        upstreamModel.map { verification.plaintextFallbacks.contains($0) } ?? false
    }

    private var policyLine: String? {
        guard let providerId = context?.providerId, configuration.isEnabled(forProviderId: providerId)
        else { return nil }
        return configuration.confidentialModelPolicy.encryptedCardLine
    }

    private var title: String { fellBack ? L("Not encrypted") : EncryptedChatCopy.badge }

    var body: some View {
        Button {
            pinned.toggle()
        } label: {
            SharedChipContent(spacing: theme.space.s4) {
                Image(systemName: fellBack ? "lock.open.fill" : "lock.fill")
                    .composerChipTextStyle(.caption, property: "caption")
                    .foregroundStyle(fellBack ? theme.status.warning.foreground : theme.status.success.foreground)
                Text(verbatim: title)
                    .composerChipTextStyle(.caption, weight: 500)
                    .composerChipInk("foreground", fallback: theme.text.secondary)
                    .lineLimit(1)
            }
            .composerChipSurface()
        }
        .composerChipButtonStyle()
        .fixedSize()
        .encryptedChatHoverCard(pinned: $pinned) {
            EncryptedChatExplainerCard(fellBack: fellBack, policyLine: policyLine) {
                pinned = false
                ManagementStateManager.shared.privacySubTabRequest = PrivacyTab.overview.rawValue
                AppDelegate.shared?.showManagementWindow(initialTab: .privacy)
            }
        }
        .accessibilityLabel(fellBack ? EncryptedChatCopy.fallbackTitle : EncryptedChatCopy.title)
        .accessibilityHint(fellBack ? EncryptedChatCopy.fallbackBody : EncryptedChatCopy.body)
        .accessibilityIdentifier("composer-encrypted-chip")
        .onReceive(NotificationCenter.default.publisher(for: .privacyFilterConfigurationChanged)) { _ in
            configuration = PrivacyFilterStore.snapshot()
        }
    }
}
