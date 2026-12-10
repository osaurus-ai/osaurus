//
//  ClarifyPromptOverlay.swift
//  osaurus
//
//  Inline prompt for the agent's `clarify` tool. Renders bottom-pinned
//  through `PromptOverlayHost` + `PromptCard` so visual chrome stays
//  identical to `SecretPromptOverlay`. The clarify-specific bits live
//  here: the list of answer rows and the optional free-form text field
//  shown beneath it (or instead of it, when no options are provided).
//
//  Three answer shapes, modeled by `ClarifyMode`:
//
//    - `.freeForm`     — no options; user types into a single text
//                        field and submits with the arrow / Return.
//    - `.singleSelect` — answer rows above + text field below. Clicking a row
//                        submits immediately; typing + Return submits
//                        the typed value (escape hatch for "my answer
//                        isn't on the menu").
//    - `.multiSelect`  — rows become checkboxes; user picks any
//                        number then taps the explicit Submit button.
//                        No free-form input here — it would muddy the
//                        structured answer ("did the typed value win
//                        or the chip selection?").
//

import AppKit
import SwiftUI

// MARK: - Overlay

struct ClarifyPromptOverlay: View {
    let state: ClarifyPromptState
    /// Questions waiting behind this one.
    var questionsAfter = 0
    let onDismiss: () -> Void

    var body: some View {
        PromptOverlayHost(onCancelDismiss: cancelAndDismiss) {
            ClarifyPromptCard(
                state: state, questionsAfter: questionsAfter, onCancel: cancelAndDismiss, onSubmitted: onDismiss)
        }
        .onDisappear {
            // Safety net: matches `SecretPromptOverlay` so the queue
            // never gets stuck when SwiftUI tears the view down for
            // unrelated reasons (window close, session switch).
            state.cancel()
        }
    }

    private func cancelAndDismiss() {
        // User-initiated dismissal (Cancel button / Esc) — lets the
        // session preserve the question in the transcript, unlike the
        // silent `cancel()` used by teardown safety nets.
        state.cancelByUser()
        onDismiss()
    }
}

extension ClarifyPromptOverlay {
    @MainActor static func inspectionCard(mode: Int, report: @escaping (String) -> Void) -> some View {
        ClarifyPromptCard(
            state: ClarifyPromptState(question: "Choose a local sample to review. **No agent is running.**",
                options: mode == 0 ? [] : ["Colors", "Typography", "Geometry with a longer option label"],
                allowMultiple: mode == 2, onSubmit: report),
            onCancel: { report("Local sample cancelled") }, onSubmitted: {}
        )
    }
}

// MARK: - Mode

/// Which interaction mode the card is rendering. Derived from
/// `state.options` + `state.allowMultiple` once at the top of `body` so
/// every downstream check (`hasChips`, `wantsTextInput`, …) reads off a
/// single source of truth rather than re-deriving from raw fields.
private enum ClarifyMode {
    case freeForm
    case singleSelect
    case multiSelect

    init(options: [String], allowMultiple: Bool) {
        if options.isEmpty {
            self = .freeForm
        } else if allowMultiple {
            self = .multiSelect
        } else {
            self = .singleSelect
        }
    }

    var hasChips: Bool { self != .freeForm }
    var wantsTextInput: Bool { self != .multiSelect }
    var isMultiSelect: Bool { self == .multiSelect }
}

// MARK: - Card

private struct ClarifyPromptCard: View {
    let state: ClarifyPromptState
    var questionsAfter = 0
    let onCancel: () -> Void
    let onSubmitted: () -> Void

    @State private var freeFormAnswer: String = ""
    @State private var selectedOptions: Set<String> = []
    @State private var isInputFocused: Bool = false
    @Environment(\.theme) private var environmentTheme
    private var theme: any ThemeProtocol { environmentTheme.catalogFamily(36) }

    private var mode: ClarifyMode {
        ClarifyMode(options: state.options, allowMultiple: state.allowMultiple)
    }

    private var canSubmitFreeForm: Bool {
        !freeFormAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSubmitMultiSelect: Bool {
        mode.isMultiSelect && !selectedOptions.isEmpty
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            PromptCard(
                pillIcon: "questionmark.bubble.fill",
                pillLabel: "Question",
                title: nil,
                descriptionMarkdown: state.question,
                footnote: expiryFootnote(now: context.date),
                onCancel: onCancel,
                emphasizesDescription: true,
                headerNote: queueNote,
                bodyContent: { optionList },
                inputRow: { inputRow }
            )
        }
        .environment(\.theme, theme)
        .onAppear { autoFocusIfNeeded() }
    }

    private var queueNote: String? {
        switch questionsAfter {
        case 0: return nil
        case 1: return L("1 more question after this")
        default: return L("\(questionsAfter) more questions after this")
        }
    }

    private func expiryFootnote(now: Date) -> PromptCardFootnote? {
        guard let expiresAt = state.expiresAt, expiresAt > now else { return nil }
        let remaining = expiresAt.formatted(.relative(presentation: .numeric, unitsStyle: .wide))
        return PromptCardFootnote(icon: "clock", text: "This question closes \(remaining) if unanswered.")
    }

    private func autoFocusIfNeeded() {
        guard mode.wantsTextInput else { return }
        // `EditableTextView.syncFocus` claims first responder from the
        // binding on the next runloop tick, so no entry-animation delay
        // race: keystrokes land in the field as soon as it's mounted.
        isInputFocused = true
    }

    // MARK: - Body slot: options

    /// One full-width row per answer, so long answers read whole and each
    /// is an easy target. ⌘1–⌘9 pick the first nine.
    @ViewBuilder
    private var optionList: some View {
        if mode.hasChips {
            VStack(spacing: PromptInspectionStyle.metric("gap", theme.space.s6, theme)) {
                ForEach(Array(state.options.enumerated()), id: \.offset) { index, option in
                    ClarifyOptionRow(
                        index: index,
                        title: option,
                        allowMultiple: mode.isMultiSelect,
                        isSelected: selectedOptions.contains(option)
                    ) { handleOptionTap(option) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func handleOptionTap(_ option: String) {
        switch mode {
        case .multiSelect:
            // Toggle membership; user submits via the Submit button.
            if selectedOptions.contains(option) {
                selectedOptions.remove(option)
            } else {
                selectedOptions.insert(option)
            }
        case .singleSelect:
            // Single-select: tapping IS the submission.
            state.submit(option)
            onSubmitted()
        case .freeForm:
            // No rows in this mode — `optionList` doesn't render any.
            break
        }
    }

    // MARK: - Input slot

    @ViewBuilder
    private var inputRow: some View {
        switch mode {
        case .multiSelect:
            multiSelectSubmitRow
        case .singleSelect, .freeForm:
            freeFormInputRow
        }
    }

    private var multiSelectSubmitRow: some View {
        HStack {
            Text(
                selectedOptions.isEmpty
                    ? "Pick one or more above."
                    : "\(selectedOptions.count) selected"
            )
            .promptText(.caption, fallback: .caption, theme: theme)
            .foregroundColor(theme.text.tertiary)
            Spacer()
            Button(action: submitMultiSelect) {
                Text(localized: "Submit")
            }
            .keyboardShortcut(.defaultAction)
            .assignedSettingsButtonStyle(.primary, size: .compact)
            .disabled(!canSubmitMultiSelect)
            .pointingHandCursor()
        }
    }

    private var freeFormInputRow: some View {
        // Different placeholder when answer rows exist: signals the input is an
        // alternate path ("type instead") rather than the only path.
        PromptReplyField(
            text: $freeFormAnswer,
            placeholder: mode.hasChips ? "Or type a custom answer…" : "Type your answer…",
            canSubmit: canSubmitFreeForm,
            isFocused: $isInputFocused,
            onSubmit: submitFreeForm,
            onEscape: onCancel
        )
    }

    // MARK: - Submission

    private func submitFreeForm() {
        guard canSubmitFreeForm else { return }
        state.submit(freeFormAnswer)
        onSubmitted()
    }

    private func submitMultiSelect() {
        guard canSubmitMultiSelect else { return }
        // Preserve the order the model gave us so chip positions reflect
        // intent (e.g. "Recommended first"); ad-hoc Set iteration would
        // shuffle them.
        let ordered = state.options.filter { selectedOptions.contains($0) }
        state.submit(ordered.joined(separator: ", "))
        onSubmitted()
    }
}

// MARK: - Option row

/// One answer: a checkbox when several can be picked, the answer in full,
/// and its ⌘-number. Single-select rows send on click.
private struct ClarifyOptionRow: View {
    @Environment(\.theme) private var environmentTheme
    private var theme: any ThemeProtocol { environmentTheme.catalogFamily(36) }
    let index: Int
    let title: String
    let allowMultiple: Bool
    let isSelected: Bool
    let onTap: () -> Void

    @State private var isHovered = false

    private var shortcut: KeyboardShortcut? {
        guard index < 9 else { return nil }
        return KeyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: theme.space.s10) {
                if allowMultiple {
                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                        .glyphSize(.body, weight: .medium)
                        .foregroundStyle(isSelected ? theme.action.primary.default.background : theme.text.tertiary)
                        .accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .promptText(.body, fallback: .body, theme: theme)
                    .foregroundColor(theme.text.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if shortcut != nil {
                    Text(verbatim: "⌘\(index + 1)")
                        .promptText(.caption, fallback: .caption, theme: theme)
                        .monospacedDigit()
                        .foregroundColor(theme.text.tertiary)
                        .accessibilityHidden(true)
                } else if !allowMultiple {
                    Image(systemName: "arrow.right")
                        .glyphSize(.micro, weight: .semibold)
                        .foregroundStyle(theme.text.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, theme.space.s12)
            .padding(.vertical, theme.space.s10)
            .contentShape(Rectangle())
            .settingsChrome(isSelected ? .selected : isHovered ? .cardHover : .surface)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut)
        .onHover { isHovered = $0 }
        .animation(theme.motion.quick, value: isHovered)
        .animation(theme.motion.quick, value: isSelected)
        .pointingHandCursor()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(
            allowMultiple
                ? Text("Adds or removes this answer.", bundle: .module)
                : Text("Sends this answer.", bundle: .module))
    }
}

// MARK: - ChipFlowLayout

/// Minimal flow layout: places children left-to-right with `spacing`
/// between them and wraps to a new line when the next child would
/// overflow the proposed width. Each child gets exactly its ideal
/// size — no equal-width column squashing.
///
/// Internal (not file-private) so other clarify surfaces can
/// reuse the same wrapping behavior as the in-chat prompt card.
struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Void
    ) -> CGSize {
        arrange(in: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Void
    ) {
        for placement in arrange(in: bounds.width, subviews: subviews).placements {
            placement.subview.place(
                at: CGPoint(
                    x: bounds.minX + placement.origin.x,
                    y: bounds.minY + placement.origin.y
                ),
                anchor: .topLeading,
                proposal: ProposedViewSize(
                    width: placement.size.width,
                    height: placement.size.height
                )
            )
        }
    }

    private struct Placement {
        var subview: LayoutSubview
        var origin: CGPoint
        var size: CGSize
    }

    private struct Arrangement {
        var placements: [Placement]
        var size: CGSize
    }

    private func arrange(in maxWidth: CGFloat, subviews: Subviews) -> Arrangement {
        var placements: [Placement] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            // Measure each subview at its ideal size (unbounded width
            // proposal) so chips like "Restaurant / cafe" claim their
            // intrinsic width instead of being squeezed to a column.
            let size = subview.sizeThatFits(.unspecified)
            // Wrap when the next chip wouldn't fit on the current line.
            // The `x > 0` guard guarantees at least one chip per line so
            // a single overlong label doesn't infinite-loop or vanish.
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            placements.append(
                Placement(
                    subview: subview,
                    origin: CGPoint(x: x, y: y),
                    size: size
                )
            )
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            totalWidth = max(totalWidth, x - spacing)
        }
        return Arrangement(
            placements: placements,
            size: CGSize(width: totalWidth, height: y + lineHeight)
        )
    }
}
