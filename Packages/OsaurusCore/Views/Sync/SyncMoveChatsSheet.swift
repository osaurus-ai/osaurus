//
//  SyncMoveChatsSheet.swift
//  osaurus
//
//  Chats From Your Old Account: each chat this Mac kept from an account it
//  left, what can be done with it, and the devices that may still be in that
//  account (`SyncMoveModel`). Nothing moves until the user asks, and what
//  would be lost or read by someone else is asked first.
//

import OsaurusSync
import SwiftUI

/// The Devices page's way in: how many chats wait, or which devices may still be in the old account.
struct SyncMoveChatsNotice: View {
    @ObservedObject var move: SyncMoveModel
    let onOpen: () -> Void
    @AppStorage("sync.moveNoticeDismissed") private var dismissed = ""

    /// Another chat or device brings a dismissed notice back.
    private var key: String {
        (move.chats.map(\.scope) + move.oldDevices.map(\.device)).sorted().joined(separator: ",")
    }

    var body: some View {
        if move.hasAccount || (move.chats.isEmpty && !move.oldDevices.isEmpty), dismissed != key {
            SettingsCallout(
                icon: "tray.and.arrow.down",
                title: move.chats.isEmpty ? "Some Devices May Still Be in Your Old Account" : "Chats From Your Old Account",
                message: Self.message(chats: move.chats.count, devices: move.oldDevices.map(Self.name)),
                verbatimMessage: true,
                tone: .info
            ) {
                SettingsButton(.primary, "Review…") { onOpen() }
            }
            .dismissible { dismissed = key }
        }
    }

    static func message(chats: Int, devices: [String]) -> String {
        var lines: [String] = []
        if chats > 0 {
            lines.append(
                String(
                    format: L("This Mac kept chats to read: %lld. Move them into your account to continue them on every device."),
                    Int64(chats)))
        }
        if !devices.isEmpty {
            lines.append(
                String(format: L("May still be in the old account: %@."), devices.formatted(.list(type: .and))))
        }
        return lines.joined(separator: " ")
    }

    static func name(_ device: LeftDevice) -> String {
        device.name ?? SyncDevicePlatform(device.platform).kindLabel
    }
}

struct SyncMoveChatsSheet: View {
    @Environment(\.theme) private var theme
    @ObservedObject var move: SyncMoveModel
    let onClose: () -> Void

    /// The chat whose unsent messages are on screen, and those.
    @State private var reviewing: ChatToMove?
    @State private var unsent: [Unsent] = []

    var body: some View {
        SettingsSheet(
            icon: "tray.and.arrow.down",
            title: "Chats From Your Old Account",
            width: SettingsSheetWidth.regular,
            primary: reviewing != nil
                ? .init(label: "Send", isEnabled: !move.isBusy, isLoading: move.isBusy, handler: { settle(send: true) })
                : .init(label: "Done", handler: onClose),
            secondary: reviewing != nil
                ? .init(label: "Don't Send…", isEnabled: !move.isBusy, handler: { settle(send: false) }) : moveAll,
            onClose: onClose
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    if let reviewing { review(reviewing) } else { list }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 420)
        }
        .environment(\.theme, theme)
    }

    private var moveAll: SettingsSheetFooter.Action? {
        if move.isMovingAll { return .init(label: "Stop", handler: move.stopMovingAll) }
        guard SyncMoveModel.movable(move.chats).count > 1 else { return nil }
        return .init(label: "Move All", isEnabled: !move.isBusy, handler: move.moveAll)
    }

    // MARK: - The chats

    @ViewBuilder
    private var list: some View {
        if !move.chats.isEmpty {
            Text(
                "Moving a chat puts it into the account this Mac is in now, where all its devices can read and continue it. The copy from the old account goes.",
                bundle: .module
            )
            .font(SettingsFont.body)
            .foregroundColor(theme.text.secondary)
            .fixedSize(horizontal: false, vertical: true)
            SettingsGroup {
                ForEach(move.chats, id: \.scope) { chat in row(chat) }
            }
        }
        if !move.oldDevices.isEmpty {
            SettingsSection(title: "May Still Be in the Old Account") {
                ForEach(move.oldDevices, id: \.device) { device in
                    SettingsRow(
                        title: SyncMoveChatsNotice.name(device),
                        description: L("Move it as you moved this Mac, then add it here. Take it off this list if you no longer have it."),
                        verbatimTitle: true,
                        verbatimDescription: true,
                        leading: { SettingsIconTile(icon: SyncDevicePlatform(device.platform).symbol) }
                    ) {
                        SettingsButton(.secondary, "Take Off List", size: .compact) { move.dismiss(device) }
                    }
                }
            }
        }
        if move.chats.isEmpty, move.oldDevices.isEmpty {
            Text("Nothing is left to move.", bundle: .module)
                .font(SettingsFont.body)
                .foregroundColor(theme.text.secondary)
        }
    }

    private func row(_ chat: ChatToMove) -> some View {
        SettingsRow(
            title: chat.title.isEmpty ? L("An untitled chat") : chat.title,
            description: move.notes[chat.scope] ?? Self.detail(chat.state),
            verbatimTitle: true,
            verbatimDescription: true
        ) {
            if move.working == chat.scope {
                SettingsSpinner(size: .small)
            } else {
                HStack(spacing: theme.space.s8) { actions(chat) }
                    .disabled(move.isBusy)
            }
        }
    }

    static func detail(_ state: MoveState) -> String {
        switch state {
        case .ready(into: nil): L("Only on this Mac, to read.")
        case .ready: L("Another device moved it already. This Mac adds what it has.")
        case .needsMainDevice: L("Your account's main device has to say where it goes.")
        case .arriving: L("The chat it goes to is still on its way here.")
        case .deleted: L("Another device moved it, and you deleted that chat since.")
        case .canResume: L("It's still in this account. You can continue it here.")
        case .resumed(readOnly: true, _, _):
            L("Waiting for one of your devices to bring this account's keys. You can read it meanwhile.")
        case let .resumed(_, unsent, _) where unsent > 0:
            String(format: L("Written here and never sent: %lld."), Int64(unsent))
        case let .resumed(_, _, memberChanges):
            String(
                format: L("Changes to who is in it that were never sent: %lld. Make them again if you still want them."),
                Int64(memberChanges))
        case .noAccount: L("Start or join an account first.")
        }
    }

    @ViewBuilder
    private func actions(_ chat: ChatToMove) -> some View {
        switch chat.state {
        case .ready, .needsMainDevice:
            SettingsButton(.secondary, "Move", size: .compact) { start(chat, MoveOptions()) }
        case .arriving:
            SettingsOverflowMenu(help: "Chat actions") {
                Button(L("Move Into a New Chat…")) { startAgain(chat) }
            }
        case .deleted:
            SettingsButton(.secondary, "Move", size: .compact) { start(chat, MoveOptions()) }
            SettingsOverflowMenu(help: "Chat actions") {
                Button(L("Delete This Copy…"), role: .destructive) { deleteCopy(chat) }
            }
        case .canResume:
            SettingsButton(.secondary, "Continue Here", size: .compact) { Task { await move.resume(chat) } }
            SettingsOverflowMenu(help: "Chat actions") {
                Button(L("Move a Copy Instead…")) { start(chat, MoveOptions()) }
            }
        case .resumed(readOnly: true, _, _):
            SettingsOverflowMenu(help: "Chat actions") {
                Button(L("Move a Copy Instead…")) { start(chat, MoveOptions()) }
            }
        case let .resumed(_, unsent, _) where unsent > 0:
            SettingsButton(.secondary, "Review…", size: .compact) {
                Task {
                    self.unsent = await move.unsent(chat)
                    reviewing = chat
                }
            }
        case .resumed:
            SettingsButton(.secondary, "OK", size: .compact) { Task { await move.settle(chat, send: false) } }
        case .noAccount:
            EmptyView()
        }
    }

    // MARK: - Asking

    private func start(_ chat: ChatToMove, _ options: MoveOptions) {
        Task {
            var options = options
            // Each answer can bring another question: who reads it, after what's missing.
            while case let .asks(question) = await move.move(chat, options: options) {
                guard SyncAccountActions.confirm(question.title, question.message, action: question.action) else { return }
                options = question.agreed
            }
        }
    }

    private func startAgain(_ chat: ChatToMove) {
        guard
            SyncAccountActions.confirm(
                L("Move it into a new chat?"),
                L("The chat it goes to hasn't arrived. If the device that has it is lost, it never will. If it does arrive later, you have both."),
                action: L("Move"))
        else { return }
        var options = MoveOptions()
        options.startAgain = true
        start(chat, options)
    }

    private func deleteCopy(_ chat: ChatToMove) {
        guard
            SyncAccountActions.confirm(
                L("Delete this copy?"),
                L("This Mac's copy of the chat is gone for good."),
                action: L("Delete"))
        else { return }
        Task { await move.deleteCopy(chat) }
    }

    // MARK: - What was never sent

    @ViewBuilder
    private func review(_ chat: ChatToMove) -> some View {
        Text(
            "You wrote this on this Mac while it was out of the account, so no one got it. Send all of it to everyone in the chat, or drop it for good. Until you choose, it stays here.",
            bundle: .module
        )
        .font(SettingsFont.body)
        .foregroundColor(theme.text.secondary)
        .fixedSize(horizontal: false, vertical: true)
        if let note = move.notes[chat.scope] {
            SettingsCallout(
                icon: "exclamationmark.circle.fill", title: "That Didn't Work", message: note, verbatimMessage: true,
                tone: .error)
        }
        SettingsGroup {
            ForEach(unsent, id: \.id) { item in
                SettingsRow(
                    title: Self.title(item.what),
                    description: item.text,
                    verbatimTitle: true,
                    verbatimDescription: true
                ) {
                    Text(
                        Date(timeIntervalSince1970: Double(item.atMs) / 1000),
                        format: .dateTime.month().day().hour().minute()
                    )
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.tertiary)
                }
            }
        }
    }

    static func title(_ kind: UnsentKind) -> String {
        switch kind {
        case .message: L("Message")
        case .edit: L("Edited message")
        case .deletion: L("Deleted message")
        case .reaction(added: true): L("Reaction")
        case .reaction: L("Removed reaction")
        case .appData: L("Chat details")
        }
    }

    private func settle(send: Bool) {
        guard let chat = reviewing else { return }
        if !send {
            guard
                SyncAccountActions.confirm(
                    L("Don't send any of it?"),
                    L("What you wrote here while this Mac was out of the account is gone for good. Messages you deleted then show again."),
                    action: L("Don't Send"))
            else { return }
        }
        Task {
            await move.settle(chat, send: send)
            if move.notes[chat.scope] == nil { reviewing = nil }
        }
    }
}
