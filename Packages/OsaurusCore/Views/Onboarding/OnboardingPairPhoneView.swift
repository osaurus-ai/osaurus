//
//  OnboardingPairPhoneView.swift
//  osaurus
//
//  The last onboarding step: add the iPhone. The words on the left as on
//  Model, and the one pairing code on the glass panel (`PhonePairingPanel`).
//  The iPhone's camera reads it: it opens the app and pairs, or takes the
//  person to the app first. Continue once a phone is added; Not now any
//  time, since Devices adds one later.
//

import SwiftUI

struct OnboardingPairPhoneView: View {
    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var inspectionEnabled
    private var theme: any ThemeProtocol { inheritedTheme.catalogFamily(55, enabled: inspectionEnabled) }

    @StateObject private var flow = PhonePairingFlow()
    let onDone: () -> Void
    let onNotNow: () -> Void

    /// The code on the onboarding panel, larger than on the Devices page: it is the whole step.
    private static let qrSide: CGFloat = 200

    private var isPaired: Bool {
        if case .paired = flow.phase { return true }
        return false
    }

    var body: some View {
        Group {

        HStack(alignment: .top, spacing: OnboardingLayout.columnGap) {
            leftColumn
                .frame(width: OnboardingLayout.brainColumnWidth, alignment: .topLeading)
            OnboardingRightPanel {
                PhonePairingPanel(flow: flow, layout: .stacked, qrSide: Self.qrSide, offersAnother: false)
                    .padding(theme.space.s32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onboardingEntrance(1, scaleFrom: 0.98)
        }
        .padding(.horizontal, OnboardingLayout.contentPadding)
        .padding(.top, OnboardingLayout.stageTopInset)
        .padding(.bottom, OnboardingLayout.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { SyncService.shared.openInBackground() }
        .onDisappear { flow.end() }

        }.environment(\.theme, theme)
    }

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: theme.space.s0) {
            Text(isPaired ? "Your iPhone is ready" : "Take your agents with you", bundle: .module)
                .catalogTypography(.heading, theme: theme, fallback: OnboardingTypography.heroTitle)
                .foregroundColor(theme.assignedColor("component.library.55.foreground", fallback: OnboardingPalette.labelPrimary))
                .fixedSize(horizontal: false, vertical: true)
                .id(isPaired)
                .transition(.opacity)

            Spacer().frame(height: theme.space.s16)

            Text(
                isPaired
                    ? L("Open Osaurus on your iPhone to chat with this Mac's agents, at home or away.")
                    : L("Add your iPhone and chat with your agents from anywhere. They keep running here, with this Mac's models, tools and files.")
            )
            .catalogTypography(.body, theme: theme, fallback: OnboardingTypography.subtitle)
            .foregroundColor(theme.assignedColor("component.library.55.secondary", fallback: OnboardingPalette.labelSecondary))
            .fixedSize(horizontal: false, vertical: true)
            .id("subtitle-\(isPaired)")
            .transition(.opacity)

            Spacer().frame(height: theme.space.s32)

            HStack(spacing: theme.space.s8) {
                if isPaired {
                    OnboardingPillButton(title: "Continue", style: .primary, trailingSymbol: "arrow.right", action: onDone)
                } else {
                    OnboardingPillButton(title: "Not now", style: .secondary, action: onNotNow)
                }
            }
        }
        .animation(theme.motion.standard, value: isPaired)
        .onboardingEntrance(0)
    }
}
