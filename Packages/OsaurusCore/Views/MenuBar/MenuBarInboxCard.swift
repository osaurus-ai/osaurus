//
//  MenuBarInboxCard.swift
//  osaurus
//
//  One request in the menu bar's Needs You list. The header says who asked
//  and where (click to open that chat); the body is the request itself;
//  the answers sit underneath: Allow / Deny, a question's choices and reply
//  field, or the button that opens a form. Same answers as the Inbox page
//  (`AttentionAnswerModel`).
//

import SwiftUI

struct MenuBarInboxCard: View {
    let item: AttentionItem
    var center: AttentionCenter = .shared

    @Environment(\.theme) private var theme
    @State private var reply = ""
    @State private var replyFocused = false
    @State private var isHeaderHovered = false

    static let avatarSide: CGFloat = 20

    private var model: AttentionAnswerModel { AttentionAnswerModel(item: item, center: center) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: theme.space.s10) {
                header
                request
                answers(now: context.date)
            }
            .padding(theme.space.s12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsChrome(.card)
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Header

    private var header: some View {
        Button(action: openConversation) {
            HStack(spacing: theme.space.s8) {
                avatar
                Text(verbatim: item.menuBarSource)
                    .font(SettingsFont.smallLabel)
                    .foregroundColor(isHeaderHovered && model.canOpen ? theme.text.primary : theme.text.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: theme.space.s6)
                if isHeaderHovered && model.canOpen {
                    Image(systemName: "arrow.up.right")
                        .glyphSize(.tiny, weight: .semibold)
                        .foregroundColor(theme.text.secondary)
                } else {
                    Text(verbatim: item.menuBarAge)
                        .font(SettingsFont.footnote)
                        .foregroundColor(theme.text.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.canOpen)
        .onHover { isHeaderHovered = $0 }
        .help(ApprovalPresentation.whoLine(item) ?? item.kind.displayName)
    }

    @ViewBuilder
    private var avatar: some View {
        if let requester = item.requester, ParticipantAvatar.isPerson(requester) {
            ParticipantAvatar(requester, diameter: Self.avatarSide, followsLibrarySize: false)
        } else if let agent = item.agentId.flatMap({ AgentManager.shared.agent(for: $0) }) {
            AgentAvatarView(
                mascotId: agent.avatar,
                name: agent.displayName,
                tint: theme.dataInk(seed: agent.name),
                diameter: Self.avatarSide,
                customImageURL: agent.customAvatarURL,
                monogramFontSize: 9,
                borderWidth: 0,
                followsLibrarySize: false
            )
        } else {
            SettingsIconTile(icon: ApprovalPresentation.icon(for: item.kind), size: Self.avatarSide)
        }
    }

    // MARK: Request

    @ViewBuilder
    private var request: some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            Text(Self.markdown(ApprovalPresentation.title(item)))
                .font(SettingsFont.rowTitle)
                .foregroundColor(theme.text.primary)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if ApprovalPresentation.showsBody(item.kind), !item.body.isEmpty {
                Text(verbatim: item.body)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.secondary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let arguments = item.argumentsPreview {
                Text(verbatim: arguments)
                    .font(SettingsFont.monoSmall)
                    .foregroundColor(theme.text.secondary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(theme.space.s8)
                    .settingsChrome(.code)
                    .help(arguments)
            }
        }
    }

    /// Questions are written by the model in markdown, like the chat card shows them.
    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
    }

    // MARK: Answers

    @ViewBuilder
    private func answers(now: Date) -> some View {
        if model.offersReply {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                if !item.replyOptions.isEmpty {
                    AttentionReplyChoices(model: model)
                }
                if !item.allowsMultipleReplies {
                    HStack(spacing: theme.space.s8) {
                        PromptReplyField(
                            text: $reply,
                            placeholder: item.replyOptions.isEmpty ? "Type your answer…" : "Or type a custom answer…",
                            canSubmit: AttentionAnswerModel.canReply(reply),
                            isFocused: $replyFocused,
                            isDefaultAction: false,
                            fieldIdentifier: "menubar-inbox-reply",
                            submitIdentifier: "menubar-inbox-reply-send",
                            onSubmit: sendReply
                        )
                        overflow
                    }
                    expiryNote(now: now)
                } else if expiry(now: now) != nil || model.hasMenu {
                    HStack(spacing: theme.space.s8) {
                        expiryNote(now: now)
                        Spacer(minLength: theme.space.s8)
                        overflow
                    }
                }
            }
        } else {
            HStack(spacing: theme.space.s8) {
                expiryNote(now: now)
                Spacer(minLength: theme.space.s8)
                if model.offersApproval {
                    if model.showsDenyButton {
                        SettingsButton(.secondary, "Deny", size: .compact) { model.answer(.denied) }
                            .accessibilityLabel(ApprovalPresentation.actionLabel("Deny", item: item))
                            .accessibilityIdentifier("menubar-inbox-deny")
                    }
                    SettingsButton(.primary, "Allow", size: .compact) { model.answer(.approved) }
                        .accessibilityLabel(ApprovalPresentation.actionLabel("Allow", item: item))
                        .accessibilityIdentifier("menubar-inbox-approve")
                } else if model.primaryOpens {
                    SettingsButton(.primary, ApprovalPresentation.openTitle(item.kind), size: .compact) {
                        openConversation()
                    }
                    .accessibilityIdentifier("menubar-inbox-open")
                }
                overflow
            }
        }
    }

    @ViewBuilder
    private var overflow: some View {
        if model.hasMenu {
            SettingsOverflowMenu(help: "More Answers", size: .compact) {
                AttentionAnswerMenuItems(model: model, open: openConversation)
            }
            .accessibilityIdentifier("menubar-inbox-more")
        }
    }

    private func expiry(now: Date) -> Date? {
        guard let expiresAt = item.expiresAt, expiresAt > now else { return nil }
        return expiresAt
    }

    @ViewBuilder
    private func expiryNote(now: Date) -> some View {
        if let expiresAt = expiry(now: now) {
            let urgent = expiresAt.timeIntervalSince(now) < 60
            HStack(spacing: theme.space.s4) {
                Image(systemName: "clock")
                    .glyphSize(.tiny)
                Text(verbatim: L("Expires \(expiresAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))"))
                    .font(SettingsFont.footnote)
                    .lineLimit(1)
            }
            .foregroundColor(urgent ? theme.status.warning.foreground : theme.text.tertiary)
            .help(L("Declined \(expiresAt.formatted(.relative(presentation: .named))) if unanswered"))
        }
    }

    // MARK: Actions

    private func sendReply() {
        if model.reply(reply) { reply = "" }
    }

    private func openConversation() {
        let model = model
        AppDelegate.shared?.performFromMenuBar { model.open() }
    }
}
