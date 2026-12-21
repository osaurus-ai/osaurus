//
//  WrappedGreetingChip.swift
//  osaurus
//
//  The way into Osaurus Wrapped: a small chip under the new-chat greeting,
//  shown during the season (`WrappedWindow.isInSeason`) to users with enough
//  history. The greeting starts the eligibility check on appear (a modifier
//  on this view would never run while it is still empty). It observes
//  `WrappedAvailability` itself, so the greeting's
//  equatable host never needs a new input for it.
//

import SwiftUI

/// Whether this user qualifies for Wrapped, worked out once per launch off
/// the main thread and used by the greeting chip.
@MainActor
final class WrappedAvailability: ObservableObject {
    static let shared = WrappedAvailability()

    @Published private(set) var isEligible = false
    private var check: Task<Bool, Never>?

    private init() {}

    /// Starts the check if it has not run yet; returns the answer.
    @discardableResult
    func eligible() async -> Bool {
        guard WrappedWindow.isInSeason else { return false }
        if let check { return await check.value }
        let task = Task { @MainActor in
            // On a cold launch the chat store opens in the background. Stats
            // computed before it is open would see no chats at all, so wait
            // for it (bounded) rather than settle on a false "not eligible".
            let storeOpen = await Self.waitForChatStore()
            // Stats are built off the main thread inside `compute`.
            let eligible = await WrappedStatsService.compute(year: WrappedWindow.reviewYear).isEligible
            self.isEligible = eligible
            // Only a "no" from an open store is final; otherwise the next
            // greeting or launch check asks again.
            if !storeOpen && !eligible { self.check = nil }
            return eligible
        }
        check = task
        return await task.value
    }

    /// True once the chat store is open; gives up after `timeout` seconds.
    /// Polls a lock-guarded flag, so the main thread never blocks.
    private static func waitForChatStore(timeout: TimeInterval = 60) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !SyncService.shared.isOpen {
            guard Date() < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return true
    }
}

struct WrappedGreetingChip: View {
    @ObservedObject private var availability = WrappedAvailability.shared
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isCloseHovered = false
    /// Review year closed with the X; hides the chip and chat snow that year.
    @AppStorage(WrappedWindow.dismissedYearKey) private var dismissedYear = 0
    private var isDismissed: Bool { WrappedWindow.isDismissed(year: dismissedYear) }

    var body: some View {
        Group {
            if WrappedWindow.isInSeason && availability.isEligible && !isDismissed {
                HStack(spacing: 6) {
                    Button {
                        WrappedWindow.show()
                    } label: {
                        WrappedFestiveChipLabel(
                            title: String(format: L("Your %@ Wrapped"), String(WrappedWindow.reviewYear)),
                            isHovered: isHovered,
                            animates: !reduceMotion
                        )
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .onHover { isHovered = $0 }

                    Button {
                        dismissedYear = WrappedWindow.reviewYear
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(theme.text.secondary)
                            .frame(width: 20, height: 20)
                            .background(
                                Circle().fill(theme.text.secondary.opacity(isCloseHovered ? 0.18 : 0.1))
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .onHover { isCloseHovered = $0 }
                    .help(L("Hide Wrapped"))
                    .accessibilityLabel(L("Hide Wrapped"))
                }
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .animation(theme.motion.springAnimation, value: availability.isEligible)
        .animation(theme.motion.springAnimation, value: isDismissed)
    }
}

/// The chip's festive face, in Osaurus brand colors. Fixed on purpose: it has to stand apart
/// from the theme's neutral chips on every theme.
private struct WrappedFestiveChipLabel: View {
    let title: String
    let isHovered: Bool
    let animates: Bool

    /// Osaurus brand: dino green into lime (`BrandPalette`), with the brand
    /// ink for text. Both greens are light, so dark ink reads where white
    /// would not.
    private static let colors = [BrandPalette.dinoGreen, BrandPalette.ShareCard.lime]
    private static let ink = BrandPalette.ShareCard.ink
    private static let glowColor = BrandPalette.dinoGreen

    @State private var shimmer = false
    @State private var glow = false
    @State private var spin = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "snowflake")
                .font(.system(size: 11, weight: .bold))
                .rotationEffect(.degrees(spin ? 360 : 0))
            Text(verbatim: title)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .lineLimit(1)
        }
        .foregroundStyle(Self.ink)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(
            Capsule().fill(LinearGradient(colors: Self.colors, startPoint: .leading, endPoint: .trailing))
        )
        // A band of light that sweeps across now and then.
        .overlay(
            GeometryReader { proxy in
                LinearGradient(
                    colors: [.white.opacity(0), .white.opacity(0.6), .white.opacity(0)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: proxy.size.width * 0.45)
                .rotationEffect(.degrees(18))
                // Travels well past the chip, so each loop has a quiet stretch
                // (repeating animations cannot pause between loops).
                .offset(x: shimmer ? proxy.size.width * 4 : -proxy.size.width * 0.7)
            }
            .clipShape(Capsule())
            .allowsHitTesting(false)
            .opacity(animates ? 1 : 0)
        )
        .overlay(Capsule().strokeBorder(BrandPalette.dinoGreenDeep.opacity(0.35), lineWidth: 0.5))
        // A soft glow that breathes.
        .shadow(color: Self.glowColor.opacity(glow ? 0.55 : 0.2), radius: glow ? 10 : 4)
        .scaleEffect(isHovered ? 1.05 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isHovered)
        .contentShape(Capsule())
        .accessibilityElement(children: .combine)
        .onAppear {
            guard animates else { return }
            withAnimation(.linear(duration: 3.6).delay(0.6).repeatForever(autoreverses: false)) {
                shimmer = true
            }
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
                glow = true
            }
            withAnimation(.linear(duration: 9).repeatForever(autoreverses: false)) {
                spin = true
            }
        }
    }
}
