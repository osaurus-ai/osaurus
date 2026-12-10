//
//  CreationDraft.swift
//  osaurus
//
//  The draft side of a creation split, shared by New Workflow and New
//  Agent: a stepper over one card that builds itself while the chat
//  beside it works, in a centered column on the canvas.
//

import SwiftUI

enum CreationDraftLayout {
    /// The draft's reading column.
    static let columnWidth: CGFloat = 560
}

/// The stepper, then the draft's card and whatever follows it, in one
/// reading column centered in the draft's pane.
struct CreationDraftColumn<Stepper: View, Content: View>: View {
    @ViewBuilder let stepper: () -> Stepper
    @ViewBuilder let content: () -> Content

    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            VStack(spacing: theme.space.s20) {
                stepper()
                content()
            }
            .frame(maxWidth: CreationDraftLayout.columnWidth)
            .padding(.horizontal, theme.space.s8)
            .padding(.vertical, theme.space.s16)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// A draft's card: what it is so far, then a footer with what is
/// happening or the next step, the main action on the right.
struct CreationDraftCard<Content: View, Footer: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s0) {
            content()
            ThemeHairlineDivider()
            footer()
                .frame(minHeight: theme.space.s32)
                .padding(.horizontal, theme.space.s20)
                .padding(.vertical, theme.space.s12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.canvas)
    }
}

/// What the chat is doing to the draft right now, in a line.
struct CreationLiveLine: View {
    /// Already localized.
    let text: String
    var spins = false

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: theme.space.s8) {
            if spins { SettingsSpinner(size: .mini) }
            Text(verbatim: text)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .id(text)
                .transition(.opacity)
        }
        .animation(reduceMotion ? nil : theme.motion.quick, value: text)
        .accessibilityElement(children: .combine)
    }
}

/// Where a creation is, the current step marked: Build → Run → Share for
/// a workflow, Describe → Shape → Create for an agent. `isActive` pulses
/// the current marker while something is happening that the person is
/// waiting on.
struct CreationStepper: View {
    /// Already localized, in order.
    let steps: [String]
    let current: Int
    var isActive = false
    /// Every step checked: the thing is made.
    var isComplete = false

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        HStack(spacing: theme.space.s6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                if index > 0 {
                    ZStack(alignment: .leading) {
                        Rectangle().fill(theme.border.default)
                        Rectangle()
                            .fill(theme.statusInk(.success))
                            .frame(width: index <= current ? nil : 0)
                    }
                    .frame(width: theme.space.s24, height: theme.stroke.default)
                    .clipped()
                }
                HStack(spacing: theme.space.s4) {
                    marker(index)
                    Text(verbatim: title)
                        .textStyle(.caption, weight: index == current ? 600 : 400)
                        .foregroundStyle(index == current ? theme.text.primary : theme.text.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .animation(reduceMotion ? nil : theme.motion.standard, value: current)
        .animation(reduceMotion ? nil : theme.motion.standard, value: isComplete)
        .onAppear { updatePulse() }
        .onChange(of: isActive) { _, _ in updatePulse() }
        .accessibilityElement()
        .accessibilityLabel(Text("Progress", bundle: .module))
        .accessibilityValue(Text(verbatim: L("Step \(current + 1) of \(steps.count): \(currentTitle)")))
    }

    private var currentTitle: String { steps.indices.contains(current) ? steps[current] : "" }

    private func updatePulse() {
        guard isActive, !reduceMotion else {
            pulse = false
            return
        }
        withAnimation(theme.motion.loop(.easeInOut, duration: 0.9, autoreverses: true)) { pulse = true }
    }

    @ViewBuilder
    private func marker(_ index: Int) -> some View {
        if index < current || (isComplete && index == current) {
            Image(systemName: "checkmark.circle.fill")
                .glyphSize(.micro, weight: .semibold)
                .foregroundStyle(theme.statusInk(.success))
                .transition(.scale.combined(with: .opacity))
        } else if index == current {
            Image(systemName: "circle.inset.filled")
                .glyphSize(.micro, weight: .semibold)
                .foregroundStyle(theme.statusInk(.info))
                .opacity(pulse ? 0.45 : 1)
                .scaleEffect(pulse ? 0.85 : 1)
        } else {
            Image(systemName: "circle")
                .glyphSize(.micro)
                .foregroundStyle(theme.text.tertiary)
        }
    }
}
