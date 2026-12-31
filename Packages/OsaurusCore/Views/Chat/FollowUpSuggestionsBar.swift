//
//  FollowUpSuggestionsBar.swift
//  osaurus
//
//  Renders AI-suggested follow-up questions for the most recent completed
//  turn as quiet clickable rows below the assistant message, on the same
//  icon and text columns as activity rows. Tapping a
//  row inserts the suggestion for review in the composer. Purely presentational:
//  the parent owns generation and insertion. Renders nothing when there are no
//  suggestions, so callers can mount it unconditionally.
//
//  Appearance is animated: the header, then the rows, fade in and rise
//  slightly, so the section arrives gently rather than popping in. The animation uses `opacity`/`offset` only (render-time transforms), so
//  it never changes the row's measured height and can't fight the table's
//  height cache.
//

import AppKit
import SwiftUI

struct SuggestionDraftTarget {
    let editor: TextViewFocusController
    let isCurrent: @MainActor () -> Bool
}

/// The table reuses cells, so the editor keeps only a weak reference to
/// this entry point. Shift-Tab enters the last row, then normal navigator
/// keys move focus. Measuring a card must never register a focus target.
struct SuggestionKeyboardEntry: NSViewRepresentable {
    final class View: NSView {
        var focusLast: () -> Bool = { false }
    }

    let target: SuggestionDraftTarget
    let last: UUID
    @Environment(\.navigatorFocus) private var focus
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> View { View() }

    func updateNSView(_ view: View, context: Context) {
        target.editor.suggestionEntry = view
        view.focusLast = { [focus, enabled, last, target] in
            guard enabled, let focus, target.isCurrent() else { return false }
            focus.wrappedValue = last
            return true
        }
    }
}

struct FollowUpSuggestionsBar: View {
    let suggestions: [String]
    let onSelect: (String) -> Void
    let target: SuggestionDraftTarget?
    @State private var lastRow = UUID()
    /// Play the entrance animation. False when a recycled table cell re-mounts
    /// a suggestion set the user has already seen (scrolled away and back), so
    /// the section doesn't re-animate on every scroll — mirrors the chart
    /// cell's `hasChartBeenDrawn` suppression.
    let animate: Bool

    @Environment(\.theme) private var environmentTheme
    private var theme: any ThemeProtocol { environmentTheme.catalogFamily(40) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredIndex: Int? = nil
    /// Drives the entrance animation. Starts already-revealed when `animate`
    /// is false so a replayed cell renders in its final state immediately.
    @State private var appeared: Bool

    init(
        suggestions: [String], animate: Bool = true, target: SuggestionDraftTarget? = nil,
        onSelect: @escaping (String) -> Void
    ) {
        self.suggestions = suggestions
        self.target = target
        self.onSelect = onSelect
        self.animate = animate
        _appeared = State(initialValue: !animate)
    }

    /// Delay between the header's reveal and the rows'.
    private let perRowStagger: Double = 0.06

    private var radius: CGFloat {
        theme.assignedMetric(NativeComponentInspectionStyle.key(40, "radius"), fallback: theme.radius.medium)
    }
    /// The library's surface and border are its default for every notice; only
    /// ones a theme chose turn the rows into a card.
    private var cardFill: Color {
        let key = NativeComponentInspectionStyle.key(40, "background")
        return theme.isCustomized(key, stock: "color.surface.raised")
            ? theme.assignedColor(key, fallback: .clear) : .clear
    }
    private var cardBorder: CGFloat {
        theme.customizedMetric(NativeComponentInspectionStyle.key(40, "borderWidth"), stock: "stroke.default", fallback: 0)
    }
    private func inset(_ field: String, _ fallback: CGFloat) -> CGFloat {
        theme.catalogLayoutMetric(
            "component.library.40.elements.layout.followUpSuggestionsBar." + field,
            inheriting: theme.customizedMetric(
                NativeComponentInspectionStyle.key(40, "padding"), stock: "space.12", fallback: fallback))
    }

    var body: some View {
        if suggestions.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                header
                    .modifier(RevealModifier(appeared: appeared, animation: reveal(index: 0)))

                VStack(alignment: .leading, spacing: theme.space.s0) {
                    ForEach(Array(suggestions.enumerated()), id: \.offset) { index, suggestion in
                        suggestionRow(index: index, suggestion: suggestion)
                    }
                }
                .background {
                    if let target {
                        SuggestionKeyboardEntry(target: target, last: lastRow)
                    }
                }
                .navigatorKeyboardScope()
                .onKeyPress(keys: [.tab]) { press in
                    guard press.isUnmodified, let target, target.isCurrent(),
                        let editor = target.editor.textView, let window = editor.window else { return .ignored }
                    return window.makeFirstResponder(editor) ? .handled : .ignored
                }
                .background(cardFill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay {
                    if cardBorder > 0 {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(theme.border.subtle, lineWidth: cardBorder)
                    }
                }
                // The hover fill reaches past the column, so the glyphs sit on
                // its edge like those of activity rows.
                .padding(.horizontal, -ActivityRowMetrics.hoverOutset)
                // The rows arrive just after the header.
                .modifier(RevealModifier(appeared: appeared, animation: reveal(index: 1)))
            }
            // No horizontal padding: the hosting cell already insets this view
            // by 16pt (matching the assistant markdown's leading/trailing), so
            // the rows line up flush with the message text above.
            .padding(.vertical, inset("body.paddingY", theme.space.s8)).catalogLayoutTarget("component.library.40.elements.layout.followUpSuggestionsBar.body.paddingY")
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            // Reveal cascade starts as soon as the section mounts. `reveal`
            // collapses the motion to an instant for reduced-motion users.
            // Skipped entirely when `animate` is false (already revealed).
            .onAppear { if animate { appeared = true } }
        }
    }

    private var header: some View {
        Text("Follow up", bundle: .module)
            .componentInspectionText(40, role: .caption, fallback: .caption, theme: theme)
            .foregroundStyle(theme.text.tertiary)
            .accessibilityAddTraits(.isHeader)
    }

    private func suggestionRow(index: Int, suggestion: String) -> some View {
        let isHovered = hoveredIndex == index
        return Button {
            onSelect(suggestion)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: theme.catalogLayoutMetric(
                "component.library.40.elements.layout.followUpSuggestionsBar.suggestionRow.horizontalGap",
                inheriting: theme.customizedMetric(
                    NativeComponentInspectionStyle.key(40, "gap"), stock: "space.8", fallback: theme.space.s8))
            ) {
                Image(systemName: "text.append")
                    .accessibilityHidden(true)
                    .glyphSize(.footnote, weight: .medium)
                    .foregroundStyle(isHovered ? theme.text.secondary : theme.text.tertiary)
                    .frame(width: ActivityRowMetrics.iconColumn)
                Text(suggestion)
                    .componentInspectionText(40, role: .body, fallback: .bodySmall, theme: theme)
                    .foregroundStyle(isHovered ? theme.text.primary : theme.text.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.catalogLayoutTarget("component.library.40.elements.layout.followUpSuggestionsBar.suggestionRow.horizontalGap")
            .padding(.horizontal, ActivityRowMetrics.hoverOutset)
            .padding(.vertical, inset("suggestionRow.paddingY", theme.space.s4)).catalogLayoutTarget("component.library.40.elements.layout.followUpSuggestionsBar.suggestionRow.paddingY")
            .frame(minHeight: theme.customizedMetric(
                NativeComponentInspectionStyle.key(40, "height"), stock: "size.control.defaultHeight",
                fallback: theme.controlSize.compactHeight))
            .background(
                isHovered ? theme.surface.hover : .clear, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .navigatorKeyboardRow(id: index == suggestions.count - 1 ? lastRow : nil) { onSelect(suggestion) }
        .allowsWindowActivationEvents(false)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.theme, theme)
        .onHover { hovering in
            hoveredIndex = hovering ? index : (hoveredIndex == index ? nil : hoveredIndex)
            // Pointing-hand cursor over a tappable suggestion. push/pop stays
            // balanced because `onHover` fires exactly once per enter/exit.
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        .animation(theme.motion.quick, value: hoveredIndex)
        .help(Text("Add to draft", bundle: .module))
        .accessibilityHint(Text("Adds to your draft without sending.", bundle: .module))
    }

    /// Per-element entrance animation. Reduced motion collapses the stagger and
    /// motion to an instant (no-op) transition.
    private func reveal(index: Int) -> Animation {
        if reduceMotion { return theme.motion.quick }
        return theme.motion.slow.delay(Double(index) * perRowStagger)
    }
}

/// Fade + slight upward slide keyed on `appeared`. Extracted so the header
/// and rows share one entrance treatment. Uses render-time
/// transforms only, so it never perturbs the hosting cell's measured height.
private struct RevealModifier: ViewModifier {
    let appeared: Bool
    let animation: Animation

    func body(content: Content) -> some View {
        content
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 6)
            .animation(animation, value: appeared)
    }
}
