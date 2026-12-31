//
//  SyncFinishChats.swift
//  osaurus
//
//  Chats that reached the account's main device only after a recovery, and
//  still have a device that was left out or miss one that stayed
//  (`SyncCore.conversationsToFinish`, `finishConversations`). They need the
//  recovery phrase once more. Read at the start, with the account, and when
//  a chat comes in; nearly always there are none.
//

import Combine
import Foundation
import OsaurusSync
import os

@MainActor
final class SyncFinishChats: ObservableObject {
    static let shared = SyncFinishChats()

    struct Chat: Equatable, Sendable {
        var scope: String
        var title: String
        /// Who else is in it, by principal. The device that was left out isn't told apart.
        var people: [String]
    }

    enum Outcome: Equatable {
        /// The chats left as they were, by name; normally none.
        case done(leftAsTheyWere: [String])
        case failed(String)
    }

    @Published private(set) var chats: [Chat] = []
    private var account: AnyCancellable?
    private var watch: OsaurusSync.Subscription?
    private var watched: ObjectIdentifier?
    private var reading: Task<Void, Never>?
    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "sync")
    /// A catch-up brings many chats at once: one read for all of them.
    private static let settle: Duration = .seconds(3)

    private init() {}

    func start() {
        guard account == nil else { return }
        account = SyncAccountModel.shared.$accountStatus.receive(on: DispatchQueue.main).sink { _ in
            MainActor.assumeIsolated { SyncFinishChats.shared.accountRead() }
        }
    }

    /// Only the account's main device has any.
    private func accountRead() {
        guard let core = SyncService.shared.core, SyncAccountModel.shared.isMainDevice else {
            watch?.cancel()
            watch = nil
            watched = nil
            reading?.cancel()
            if !chats.isEmpty { chats = [] }
            return
        }
        if watched != ObjectIdentifier(core) {
            watched = ObjectIdentifier(core)
            watch?.cancel()
            let seen = OSAllocatedUnfairLock<Set<String>>(initialState: [])
            watch = core.subscribeConversations { changes in
                let isNew = seen.withLock { seen in
                    changes.reduce(false) { found, change in
                        guard case .changed(let conversation) = change else { return found }
                        return seen.insert(conversation.scope).inserted || found
                    }
                }
                guard isNew else { return }
                Task { @MainActor in SyncFinishChats.shared.read(core, after: Self.settle) }
            }
        }
        read(core, after: .zero)
    }

    private func read(_ core: SyncCore, after delay: Duration) {
        reading?.cancel()
        reading = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let chats = await Task.detached(priority: .utility) { Self.chats(core) }.value
            guard !Task.isCancelled, SyncService.shared.core === core, self.chats != chats else { return }
            self.chats = chats
        }
    }

    nonisolated static func chats(_ core: SyncCore) -> [Chat] {
        guard let scopes = try? core.conversationsToFinish(), !scopes.isEmpty else { return [] }
        let me = (try? core.userKey()).map { "u:" + $0 }
        return scopes.map { scope in
            Chat(
                scope: scope, title: SyncVersion2.chatName(scope, core: core),
                people: ((try? core.conversation(scope: scope))?.members ?? []).map(\.principal).filter { $0 != me })
        }
    }

    static func finish(phrase: String, core: SyncCore) async -> Outcome {
        do {
            let left = try await Task.detached(priority: .userInitiated) { () -> [String] in
                let left = try SyncAccountPhrase.use(phrase) { try core.finishConversations(phrase: $0) }
                core.syncNow()
                return left.map { SyncVersion2.chatName($0, core: core) }
            }.value
            log.notice("finished chats after a recovery, \(left.count, privacy: .public) left as they were")
            return .done(leftAsTheyWere: left)
        } catch {
            log.error("finishing chats: \(error.syncLogDetail, privacy: .public)")
            let isWrong = (error as? SyncError)?.code == SyncErrorCode.invalidInput
            return .failed(isWrong ? SyncAccountPhrase.wrong : error.syncUserMessage)
        }
    }

    /// The chats by name, with who else is in each.
    static func names(_ chats: [Chat]) -> String {
        chats.map { chat in
            let people = chat.people.map(SyncRecoverySheet.person)
            return people.isEmpty
                ? chat.title : String(format: L("%@ (with %@)"), chat.title, people.formatted(.list(type: .and)))
        }.joined(separator: "; ")
    }
}
