//
//  AttentionAnswerModel.swift
//  osaurus
//
//  Which answers a waiting request offers, which one is primary, and what
//  goes in its ⋯ menu. The Inbox page row and the menu-bar card both read
//  this, so a request offers the same choices wherever it is answered.
//

import SwiftUI

@MainActor
struct AttentionAnswerModel {
    let item: AttentionItem
    var center: AttentionCenter = .shared

    func offers(_ action: AttentionAction) -> Bool { item.actions.contains(action) }

    var canOpen: Bool { offers(.open) || item.effectiveLink != nil }
    var offersApproval: Bool { offers(.approve) }
    /// Deny sits beside Allow; without Allow it moves to the menu.
    var showsDenyButton: Bool { offers(.approve) && offers(.deny) }
    var offersReply: Bool { offers(.reply) }
    /// Forms and secrets are answered where they live: the primary button opens them.
    var primaryOpens: Bool { !offers(.approve) && !offers(.reply) && canOpen }

    var menuAllowsForConversation: Bool { offers(.allowForConversation) }
    var menuDenies: Bool { offers(.deny) && !offers(.approve) }
    var menuDismisses: Bool { offers(.dismiss) && !offers(.deny) }
    var menuOpens: Bool { canOpen && (offers(.approve) || offers(.reply)) }
    var hasMenu: Bool { menuAllowsForConversation || menuDenies || menuDismisses || menuOpens }

    func answer(_ outcome: AttentionResolution.Outcome) {
        center.resolve(id: item.id, with: AttentionProducers.inline(outcome))
    }

    static func trimmedReply(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func canReply(_ text: String) -> Bool {
        let trimmed = trimmedReply(text)
        return !trimmed.isEmpty && trimmed.count <= AttentionLimits.textCharacters
    }

    /// False when the text is empty or too long, or the request was
    /// already answered elsewhere.
    @discardableResult
    func reply(_ text: String) -> Bool {
        guard Self.canReply(text) else { return false }
        return center.resolve(id: item.id, with: AttentionProducers.inline(.replied, replyText: Self.trimmedReply(text)))
    }

    func open() { AttentionOpener.open(item) }
}

/// A question's suggested answers as chips. A tap sends a single choice;
/// when several are allowed the chips toggle and Submit sends them in the
/// agent's order, as the chat's own question card does.
struct AttentionReplyChoices: View {
    let model: AttentionAnswerModel
    var onAnswered: (() -> Void)? = nil

    @Environment(\.theme) private var theme
    @State private var selected: Set<String> = []

    private var options: [String] { model.item.replyOptions }
    private var allowsMultiple: Bool { model.item.allowsMultipleReplies }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            ChipFlowLayout(spacing: theme.space.s6, lineSpacing: theme.space.s6) {
                ForEach(options, id: \.self) { option in
                    FilterChip(
                        option,
                        icon: allowsMultiple ? (selected.contains(option) ? "checkmark.circle.fill" : "circle") : nil,
                        isSelected: selected.contains(option)
                    ) { tap(option) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if allowsMultiple {
                HStack(spacing: theme.space.s8) {
                    Group {
                        if selected.isEmpty {
                            Text(localized: "Pick one or more above.")
                        } else {
                            Text(localized: "\(selected.count) selected")
                        }
                    }
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.tertiary)
                    Spacer(minLength: theme.space.s8)
                    SettingsButton(.primary, "Submit", size: .compact, action: submitSelection)
                        .disabled(selected.isEmpty)
                }
            }
        }
    }

    private func tap(_ option: String) {
        guard allowsMultiple else {
            if model.reply(option) { onAnswered?() }
            return
        }
        if selected.contains(option) { selected.remove(option) } else { selected.insert(option) }
    }

    private func submitSelection() {
        let ordered = options.filter { selected.contains($0) }
        if model.reply(ordered.joined(separator: ", ")) { onAnswered?() }
    }
}

/// The ⋯ menu of a waiting request: whatever isn't the primary answer.
struct AttentionAnswerMenuItems: View {
    let model: AttentionAnswerModel
    /// Replaces `model.open()`, for surfaces that must close before the chat comes forward.
    var open: (() -> Void)? = nil

    var body: some View {
        if model.menuAllowsForConversation {
            Button { model.answer(.allowedForConversation) } label: {
                Label(L("Allow for This Conversation"), systemImage: "checkmark")
            }
        }
        if model.menuDenies {
            Button { model.answer(.denied) } label: {
                Label(L("Deny"), systemImage: "hand.raised")
            }
        }
        if model.menuDismisses {
            Button { model.answer(.dismissed) } label: {
                Label(L("Dismiss"), systemImage: "xmark.circle")
            }
        }
        if model.menuOpens {
            Divider()
            Button { (open ?? model.open)() } label: {
                Label(L("Open Conversation"), systemImage: "bubble.left")
            }
        }
    }
}
