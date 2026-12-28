//
//  SyncMoveModel.swift
//  osaurus
//
//  The chats kept from an account this Mac left, and moving them into the
//  one it is in now (`SyncCore.moveStatus`, `moveChat`), taking one up again
//  in the account it came from (`resumeChat`), and what was written here
//  that no one got (`unsent`). Nothing moves by itself: each chat moves when
//  the user asks, one at a time, and whatever would be lost or shown to
//  someone is a question first (`SyncMoveQuestion`).
//

import Foundation
import OsaurusSync
import os

@MainActor
final class SyncMoveModel: ObservableObject {
    static let shared = SyncMoveModel()

    /// What is still to move, as the core reports it. Nil until read.
    @Published private(set) var status: MoveStatus?
    /// The chat being moved, taken up again or settled now, by scope.
    @Published private(set) var working: String?
    /// Moving all of them, one after the other.
    @Published private(set) var isMovingAll = false
    /// Why a chat didn't move the last time it was asked to, by scope.
    @Published private(set) var notes: [String: String] = [:]

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "sync.move")
    private var observers: [NSObjectProtocol] = []

    private init() {}

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [
            SyncService.didOpenNotification, SyncService.didReplaceIdentityNotification,
            SyncService.devicesDidChangeNotification,
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { SyncMoveModel.shared.refresh() }
            })
        }
        observers.append(
            center.addObserver(forName: SyncService.didReceiveEventNotification, object: nil, queue: .main) { note in
                guard let event = note.userInfo?[SyncService.eventUserInfoKey] as? CoreEvent else { return }
                MainActor.assumeIsolated {
                    if case .moveStatusChanged = event { SyncMoveModel.shared.refresh() }
                }
            })
        refresh()
    }

    // MARK: - Reading

    var chats: [ChatToMove] { status?.chats ?? [] }
    var oldDevices: [LeftDevice] { status?.oldDevices ?? [] }
    /// This Mac is in an account a chat could move to.
    var hasAccount: Bool { chats.contains { $0.state != .noAccount } }
    var isBusy: Bool { working != nil || isMovingAll }

    /// The ones Move All takes: they can move now, and nobody else would read them.
    static func movable(_ chats: [ChatToMove]) -> [ChatToMove] {
        chats.filter {
            guard case .ready = $0.state else { return false }
            return $0.readers.isEmpty
        }
    }

    func refresh() {
        guard let core = SyncService.shared.core else {
            status = nil
            notes = [:]
            return
        }
        Task {
            let read = await Task.detached(priority: .utility) { () -> MoveStatus? in
                guard var read = try? core.moveStatus() else { return nil }
                if !((try? core.leftAccounts()) ?? []).isEmpty {
                    try? SyncConversationStore.shared.performWrite { SyncDeviceKeys.adoptMovedChats(core: $0) }
                }
                // What the apps keep for themselves (lists of agents, runs) is made anew in the new account.
                read.chats.removeAll { chat in
                    (try? core.conversation(scope: chat.scope)).flatMap { $0 }.map(SyncConversationMapper.isAppInternal)
                        ?? false
                }
                return read
            }.value
            guard SyncService.shared.core === core else { return }
            if status != read { status = read }
            let scopes = Set(chats.map(\.scope))
            if notes.keys.contains(where: { !scopes.contains($0) }) { notes = notes.filter { scopes.contains($0.key) } }
        }
    }

    // MARK: - Moving

    /// What came of asking a chat to move.
    enum Result: Equatable {
        case moved(scope: String)
        /// Something has to be answered first. Nothing changed.
        case asks(SyncMoveQuestion)
        /// It can't move now, and `notes` says why. Nothing changed.
        case waits
    }

    /// Moves one chat with what the user agreed to so far.
    func move(_ chat: ChatToMove, options: MoveOptions) async -> Result {
        guard let core = SyncService.shared.core, working == nil else { return .waits }
        working = chat.scope
        notes[chat.scope] = nil
        defer {
            working = nil
            refresh()
        }
        do {
            var options = options
            options.names = Self.names(for: chat, core: core)
            let asked = options
            let outcome = try await Task.detached(priority: .userInitiated) {
                try core.moveChat(scope: chat.scope, options: asked)
            }.value
            switch outcome {
            case let .moved(scope):
                Self.log.notice("moved a chat")
                core.syncNow()
                return .moved(scope: scope)
            case .blocked:
                if let question = SyncMoveQuestion(outcome, title: chat.title, asked: asked, name: Self.name) {
                    return .asks(question)
                }
                notes[chat.scope] = SyncMoveQuestion.note(outcome)
                return .waits
            }
        } catch {
            Self.log.error("move: \(error.syncLogDetail, privacy: .public)")
            notes[chat.scope] = error.syncUserMessage
            return .waits
        }
    }

    /// Moves every chat that can move with nothing to ask, one after the other. The rest stay, and say why.
    func moveAll() {
        guard !isBusy else { return }
        isMovingAll = true
        Task {
            defer { isMovingAll = false }
            for chat in Self.movable(chats) {
                guard isMovingAll else { return }
                if case let .asks(question) = await move(chat, options: MoveOptions()) {
                    notes[chat.scope] = question.message
                }
            }
        }
    }

    func stopMovingAll() { isMovingAll = false }

    func note(_ chat: ChatToMove, _ text: String) { notes[chat.scope] = text }

    /// The names for the labels on what others wrote: agents by theirs. People go by the device they wrote on.
    private static func names(for chat: ChatToMove, core: SyncCore) -> [MemberName] {
        chat.readers.map { MemberName(member: $0, name: name($0)) }
    }

    /// Somebody in a chat, by `Message.author`. This Mac knows no names for other people yet.
    static func name(_ member: String) -> String {
        String(format: L("someone else (%@)"), String(member.dropFirst(2).prefix(8)))
    }

    // MARK: - Taking a chat up again

    func resume(_ chat: ChatToMove) async {
        await run(chat) { try $0.resumeChat(scope: chat.scope) }
    }

    func deleteCopy(_ chat: ChatToMove) async {
        await run(chat) { try $0.deleteLocalConversation(scope: chat.scope) }
    }

    /// What was written here after this Mac left and that no one got.
    func unsent(_ chat: ChatToMove) async -> [Unsent] {
        guard let core = SyncService.shared.core else { return [] }
        return await Task.detached(priority: .userInitiated) { (try? core.unsent(scope: chat.scope)) ?? [] }.value
    }

    /// Sends all of it for everyone in the chat, or drops it for good. Either ends the notice about member changes.
    func settle(_ chat: ChatToMove, send: Bool) async {
        await run(chat) {
            try $0.settleUnsent(scope: chat.scope, send: send)
            $0.syncNow()
        }
    }

    func dismiss(_ device: LeftDevice) {
        guard let core = SyncService.shared.core else { return }
        Task {
            _ = await Task.detached(priority: .userInitiated) { try? core.dismissOldDevice(device: device.device) }.value
            refresh()
        }
    }

    private func run(_ chat: ChatToMove, _ action: @escaping @Sendable (SyncCore) throws -> Void) async {
        guard let core = SyncService.shared.core, working == nil else { return }
        working = chat.scope
        notes[chat.scope] = nil
        defer {
            working = nil
            refresh()
        }
        do {
            try await Task.detached(priority: .userInitiated) { try action(core) }.value
        } catch {
            Self.log.error("chat from an old account: \(error.syncLogDetail, privacy: .public)")
            notes[chat.scope] =
                (error as? SyncError)?.code == SyncErrorCode.permissionDenied
                ? L("Some of it can't be sent from this Mac: it's by an agent that no longer runs here, or changes a message this account didn't write. You can leave it, or not send any of it.")
                : error.syncUserMessage
        }
    }
}

extension MoveOptions {
    /// Nothing agreed to: whatever would be lost or shown to someone comes back as a question.
    init() {
        self.init(
            withoutMissing: false, keepTheirs: false, startAgain: false, insteadOfResuming: false, names: [], shownTo: [])
    }
}

/// What has to be answered before a chat moves: counts of what would be lost, who would read it, or where
/// it goes. `agreed` are the options for going on, and only the ones the question names.
struct SyncMoveQuestion: Equatable {
    var title: String
    var message: String
    var action: String
    var agreed: MoveOptions

    /// Nil when there is nothing to agree to: it waits for another device, or it's worth trying again.
    init?(_ outcome: MoveOutcome, title chat: String, asked: MoveOptions, name: (String) -> String) {
        guard case let .blocked(_, _, deleted, canResume, files, unreadable, differing, readers, _) = outcome else {
            return nil
        }
        var agreed = asked
        var lines: [String] = []
        if deleted {
            lines.append(L("Another device moved it, and you deleted that chat since. This makes a new chat from this Mac's copy."))
            agreed.startAgain = true
        }
        if canResume {
            lines.append(L("It's still in this account, where you can continue it. Moving it makes a second copy."))
            agreed.insteadOfResuming = true
        }
        if files > 0 {
            lines.append(String(format: L("Files that aren't on this Mac and stay out: %lld."), Int64(files)))
            agreed.withoutMissing = true
        }
        if unreadable > 0 {
            lines.append(
                String(
                    format: L("Messages this Mac can't read: %lld. They're gone for good once the chat has moved."),
                    Int64(unreadable)))
            agreed.withoutMissing = true
        }
        if differing > 0 {
            lines.append(
                String(
                    format: L("Messages and settings that differ from what another device moved: %lld. The ones there stay, and this Mac's are gone for good."),
                    Int64(differing)))
            agreed.keepTheirs = true
        }
        if !readers.isEmpty {
            lines.append(
                String(
                    format: L("Others are in the chat it goes to and will read it: %@."),
                    readers.map(name).formatted(.list(type: .and))))
            agreed.shownTo = readers
        }
        guard !lines.isEmpty else { return nil }
        title = String(format: L("Move “%@”?"), chat.isEmpty ? L("An untitled chat") : chat)
        message = lines.joined(separator: "\n\n")
        action = files + unreadable + differing > 0 ? L("Move Without Them") : L("Move")
        self.agreed = agreed
    }

    /// Why a chat waits, when there is nothing to agree to.
    static func note(_ outcome: MoveOutcome) -> String? {
        guard case let .blocked(needsMainDevice, arriving, _, _, _, _, _, _, refused) = outcome else { return nil }
        if needsMainDevice {
            return L("Your account's main device was asked where it goes. Open Osaurus there, then move it again.")
        }
        if arriving { return L("The chat it goes to is still on its way here. Try again when it's in your chats.") }
        return refused == nil ? nil : L("It didn't move, and nothing changed. Try again.")
    }
}
