//
//  SyncRecovery.swift
//  osaurus
//
//  Making this Mac the account's main device with the recovery phrase, when
//  the old one is lost, stolen or being replaced (`SyncCore.checkpointOptions`,
//  `makeMainDevice`). The user says which devices stay and who else goes;
//  the core decides whether that can be done. The phrase goes straight to the
//  core: it is never kept here, stored or logged.
//

import Foundation
import OsaurusSync
import os

@MainActor
final class SyncRecovery: ObservableObject {
    enum Reason { case lost, replacing }

    enum Step: Equatable {
        case reason, devices, people, phrase
        /// This Mac is the main device. The chats in which nothing changed yet, by name; normally none.
        case done(leftAsTheyWere: [String])
    }

    @Published private(set) var step: Step = .reason
    @Published private(set) var reason: Reason?
    @Published private(set) var options: CheckpointOptions?
    /// The devices that stay. This Mac always does.
    @Published private(set) var keep: Set<String> = []
    /// Who goes with the devices left out: nobody unless the user says so.
    @Published var peopleOut: Set<PersonOut> = []
    /// The chats a device took this account out of that the user goes back into.
    @Published var rejoin: Set<String> = []
    @Published private(set) var isWorking = false
    @Published private(set) var problem: String?

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "sync.recovery")

    // MARK: - Steps

    func choose(_ reason: Reason) {
        self.reason = reason
        Task { await load(keeping: nil) }
    }

    /// Reads the devices that can stay. `kept` are the ones ticked before, when the list is shown again because it
    /// changed; a device that wasn't on it then is ticked as at the start.
    private func load(keeping kept: (ticked: Set<String>, shown: Set<String>)?) async {
        guard let core = SyncService.shared.core, let reason, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let read = try await Task.detached(priority: .userInitiated) { try core.checkpointOptions() }.value
            options = read
            keep = Self.ticked(read, reason: reason, before: kept)
            peopleOut = []
            rejoin = []
            step = .devices
            if kept == nil { problem = nil }
        } catch {
            Self.log.error("recovery options: \(error.syncLogDetail, privacy: .public)")
            problem = Self.message(error)
        }
    }

    /// Replacing keeps what the core suggests. After a loss or a theft only this Mac is ticked, and the user adds the
    /// devices in front of them.
    nonisolated static func ticked(
        _ options: CheckpointOptions, reason: Reason, before: (ticked: Set<String>, shown: Set<String>)? = nil
    ) -> Set<String> {
        Set(
            options.devices.filter { device in
                if device.isSelf { return true }
                if let before, before.shown.contains(device.device) { return before.ticked.contains(device.device) }
                return reason == .replacing && device.suggested
            }.map(\.device))
    }

    func setKeeps(_ keeps: Bool, _ device: CheckpointDevice) {
        guard !device.isSelf else { return }
        if keeps { keep.insert(device.device) } else { keep.remove(device.device) }
        // What they did differs with who is left out.
        peopleOut = []
        rejoin = []
    }

    /// The devices that are out of the account once this is done.
    var leftOut: [CheckpointDevice] { (options?.devices ?? []).filter { !keep.contains($0.device) } }

    /// What the devices left out did that stays, unless the user says otherwise.
    var chats: [Chat] { options.map { Self.chats($0, keep: keep) } ?? [] }

    func next() {
        problem = nil
        switch step {
        case .devices: step = chats.isEmpty ? .phrase : .people
        case .people: step = .phrase
        default: break
        }
    }

    func back() {
        problem = nil
        switch step {
        case .devices: step = .reason
        case .people: step = .devices
        case .phrase: step = chats.isEmpty ? .devices : .people
        default: break
        }
    }

    /// Asks the core. The words aren't kept: the field clears itself.
    func finish(phrase: String) async {
        guard let core = SyncService.shared.core, let options, !isWorking else { return }
        isWorking = true
        problem = nil
        let (keep, out, rejoin) = (Array(keep), Array(peopleOut), Array(rejoin))
        do {
            let left = try await Task.detached(priority: .userInitiated) { () -> [String] in
                let left = try SyncAccountPhrase.use(phrase) {
                    try core.makeMainDevice(
                        phrase: $0, options: options.id, keep: keep, peopleOut: out, rejoin: rejoin)
                }
                core.syncNow()
                return left.map { SyncVersion2.chatName($0, core: core) }
            }.value
            Self.log.notice("this Mac is the main device now, \(left.count, privacy: .public) chats left as they were")
            isWorking = false
            step = .done(leftAsTheyWere: left)
            SyncAccountModel.shared.dismissChatsNotReached()
            SyncAccountModel.shared.refresh()
            SyncStatusModel.shared.refresh()
        } catch {
            isWorking = false
            Self.log.error("recovery: \(error.syncLogDetail, privacy: .public)")
            problem = Self.message(error, withPeople: !out.isEmpty || !rejoin.isEmpty)
            switch (error as? SyncError)?.code {
            case SyncErrorCode.optionsChanged:
                // Nothing is tried again by itself: the user looks at the list as it is now.
                await load(keeping: (self.keep, Set(options.devices.map(\.device))))
            case SyncErrorCode.permissionDenied where !out.isEmpty || !rejoin.isEmpty:
                peopleOut = []
                self.rejoin = []
                step = .people
            default:
                break
            }
        }
    }

    nonisolated static func message(_ error: Error, withPeople: Bool = false) -> String {
        switch (error as? SyncError)?.code {
        case SyncErrorCode.invalidInput: SyncAccountPhrase.wrong
        case SyncErrorCode.optionsChanged:
            L("Nothing was changed: something happened in your account meanwhile. Check the list again.")
        case SyncErrorCode.permissionDenied where withPeople:
            L("Nothing was changed: one of the people or chats you chose can't be settled from this Mac, for example the owner of a chat. Choose again.")
        case SyncErrorCode.deviceRevoked:
            L("This Mac left your account, or an earlier recovery left it out, so it can't become the main device. Leave the account and add this Mac again.")
        default: error.syncUserMessage
        }
    }

    // MARK: - What the devices left out did

    struct Person: Equatable, Identifiable {
        var principal: String
        /// The device that let them in, or that they call theirs.
        var device: String
        var claimsDevice: Bool
        var recent: Bool
        /// The user may take them out.
        var canGo: Bool
        var id: String { principal + device }
    }

    struct Chat: Equatable, Identifiable {
        var scope: String
        var people: [Person] = []
        /// What stands and is only shown.
        var others: [CheckpointChange] = []
        /// A device took this account out of it.
        var leftBy: String?
        var canRejoin = false
        var id: String { scope }
    }

    /// Whoever says a device left out is theirs comes first, then the people it let in.
    nonisolated static func chats(_ options: CheckpointOptions, keep: Set<String>) -> [Chat] {
        options.conversations.compactMap { conversation in
            var chat = Chat(scope: conversation.scope)
            for claim in conversation.alsoAs where !keep.contains(claim.device) {
                chat.people.append(
                    Person(
                        principal: claim.principal, device: claim.device, claimsDevice: true, recent: false,
                        canGo: conversation.canGo.contains(claim.principal)))
            }
            for change in conversation.changes where !keep.contains(change.device) {
                switch change.what {
                case .letIn:
                    guard !chat.people.contains(where: { $0.principal == change.principal }) else { continue }
                    chat.people.append(
                        Person(
                            principal: change.principal, device: change.device, claimsDevice: false,
                            recent: change.recent, canGo: conversation.canGo.contains(change.principal)))
                case .left:
                    chat.leftBy = change.device
                    chat.canRejoin = conversation.canRejoin
                case .changedRole, .removed, .hostsAgent:
                    chat.others.append(change)
                }
            }
            return chat.people.isEmpty && chat.others.isEmpty && chat.leftBy == nil ? nil : chat
        }
    }

    /// Everyone a device let in or who calls it theirs that the user may take out.
    func everyone(from device: String) -> Set<PersonOut> {
        Set(
            chats.flatMap { chat in
                chat.people.filter { $0.device == device && $0.canGo }
                    .map { PersonOut(scope: chat.scope, principal: $0.principal) }
            })
    }
}

/// The recovery phrase as the user types it.
enum SyncAccountPhrase {
    static var wrong: String {
        L("That isn't this account's recovery phrase. Check the words and their order. Nothing was changed.")
    }

    /// Enough words to try.
    static func isComplete(_ typed: String) -> Bool { words(typed).count == 24 }

    private static func words(_ typed: String) -> [String] {
        typed.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
    }

    /// The words themselves, then the account phrase they make if they are an Osaurus recovery phrase: an account
    /// upgraded with a wallet has the root the wallet derives, and its owner may only have written down those words.
    static func candidates(_ typed: String) -> [String] {
        let words = words(typed)
        var all = [words.joined(separator: " ")]
        if var master = try? MasterKeyMnemonic.key(fromMnemonic: words) {
            defer { master.zeroOut() }
            var root = SyncWalletLink.rootEntropy(masterKey: master)
            defer { root.zeroOut() }
            if let derived = try? MasterKeyMnemonic.mnemonic(forKey: root) { all.append(derived.joined(separator: " ")) }
        }
        return all
    }

    /// Runs `action` with the first of `candidates` the core takes. It refuses a phrase that isn't the account's
    /// before it changes anything.
    static func use<T>(_ typed: String, _ action: (String) throws -> T) throws -> T {
        var refused: Error?
        for phrase in candidates(typed) {
            do {
                return try action(phrase)
            } catch let error as SyncError where error.code == SyncErrorCode.invalidInput {
                refused = refused ?? error
            }
        }
        throw refused ?? CancellationError()
    }
}
