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
/// the main thread and shared by the greeting chip and the one-time auto-open.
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
            // Stats are built off the main thread inside `compute`.
            let eligible = await WrappedStatsService.compute(year: WrappedWindow.reviewYear).isEligible
            self.isEligible = eligible
            return eligible
        }
        check = task
        return await task.value
    }
}

struct WrappedGreetingChip: View {
    @ObservedObject private var availability = WrappedAvailability.shared
    @Environment(\.theme) private var theme
    @State private var isHovered = false

    var body: some View {
        Group {
            if WrappedWindow.isInSeason && availability.isEligible {
                Button {
                    WrappedWindow.show()
                } label: {
                    HStack(spacing: theme.space.s6) {
                        Image(systemName: "snowflake")
                            .glyphSize(.tiny, weight: .semibold)
                        Text(verbatim: String(format: L("Your %@ Wrapped"), String(WrappedWindow.reviewYear)))
                            .lineLimit(1)
                    }
                    .textStyle(.footnote, weight: 600)
                    .foregroundColor(theme.text.primary)
                    .padding(.horizontal, theme.space.s12)
                    .padding(.vertical, theme.space.s6)
                    .background(Capsule().fill(isHovered ? theme.surface.pressed : theme.surface.hover))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .onHover { isHovered = $0 }
                .accessibilityLabel(Text(verbatim: String(format: L("Your %@ Wrapped"), String(WrappedWindow.reviewYear))))
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(theme.motion.springAnimation, value: availability.isEligible)
    }
}
