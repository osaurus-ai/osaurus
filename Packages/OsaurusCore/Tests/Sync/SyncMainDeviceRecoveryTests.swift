//
//  SyncMainDeviceRecoveryTests.swift
//  OsaurusCoreTests
//
//  This Mac becomes the main device with the recovery phrase, against real
//  cores: after a loss and when replacing, with the wrong phrase, with a list
//  that changed meanwhile, and the alarm when another device did it.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncMainDeviceRecoveryTests {
    private typealias Bed = SyncAccountBed

    private func devices(_ recovery: SyncRecovery, _ reason: SyncRecovery.Reason) async throws {
        recovery.choose(reason)
        try await Bed.waitUntil("the devices are listed") { recovery.step == .devices && !recovery.isWorking }
    }

    @Test
    func aLostMainDeviceIsOutAndTheChatsStay() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            let mac = try await Bed.mac()
            let pc = try Bed.Peer("pc")
            let phrase = try Bed.upgrade(pc.core, seed: 61)
            try await Bed.add(mac, to: pc.core)
            let scope = try Bed.chat("Trip", in: pc.core)
            try await Bed.arrives(scope, at: mac, from: pc.core)
            account.refresh()
            try await Bed.waitUntil("the Mac may recover") { account.canRecover }

            let recovery = SyncRecovery()
            try await devices(recovery, .lost)
            let me = mac.deviceKey()
            #expect(recovery.keep == [me], "after a loss only this Mac is ticked")
            #expect(recovery.leftOut.map(\.device) == [pc.key])
            let own = try #require(recovery.options?.devices.first { $0.isSelf })
            recovery.setKeeps(false, own)
            #expect(recovery.keep == [me], "this Mac always stays")
            recovery.next()
            #expect(recovery.step == .phrase, "nobody was let in, so there is nothing to ask about")

            let other = try MasterKeyMnemonic.mnemonic(forKey: Data(repeating: 9, count: 32)).joined(separator: " ")
            await recovery.finish(phrase: other)
            #expect(recovery.step == .phrase)
            #expect(recovery.problem == SyncAccountPhrase.wrong)
            #expect(try mac.accountStatus().admin == pc.key, "a wrong phrase changes nothing")

            await recovery.finish(phrase: "  " + phrase.uppercased() + "\n")
            #expect(recovery.step == .done(leftAsTheyWere: []))
            let status = try mac.accountStatus()
            #expect(status.admin == me)
            #expect(status.members.first { $0.device == pc.key }?.standing != .active)
            #expect(try mac.conversation(scope: scope)?.messageCount == 1)
            _ = try Bed.send("Still here", in: scope, by: mac)
            account.refresh()
            try await Bed.waitUntil("the page shows it") { account.isMainDevice }
            #expect(account.alarm == nil, "the device that did it isn't alarmed")
            #expect(!account.canRecover)
            try await pc.core.close()
        }
    }

    @Test
    func replacingKeepsTheOthersAndAChangedListIsShownAgain() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            let mac = try await Bed.mac()
            let pc = try Bed.Peer("pc")
            let phrase = try Bed.upgrade(pc.core, seed: 62)
            try await Bed.add(mac, to: pc.core)
            account.refresh()

            let recovery = SyncRecovery()
            try await devices(recovery, .replacing)
            let suggested = Set((recovery.options?.devices ?? []).filter { $0.suggested || $0.isSelf }.map(\.device))
            #expect(recovery.keep == suggested)

            // Another device comes in while the list is on screen.
            let tablet = try Bed.Peer("tablet")
            try await Bed.add(tablet.core, to: pc.core)
            try await Bed.waitUntil("the Mac lists the tablet") {
                try mac.accountStatus().members.contains { $0.device == tablet.key }
            }
            for device in recovery.options?.devices ?? [] { recovery.setKeeps(true, device) }
            recovery.next()
            await recovery.finish(phrase: phrase)
            #expect(try mac.accountStatus().admin == pc.key, "nothing is tried again by itself")
            #expect(recovery.step == .devices)
            #expect(recovery.problem != nil)
            #expect(recovery.options?.devices.contains { $0.device == tablet.key } == true)
            #expect(recovery.keep.contains(pc.key), "what was ticked stays ticked")

            for device in recovery.options?.devices ?? [] { recovery.setKeeps(true, device) }
            recovery.next()
            await recovery.finish(phrase: phrase)
            #expect(recovery.step == .done(leftAsTheyWere: []))
            let status = try mac.accountStatus()
            #expect(status.admin == mac.deviceKey())
            #expect(status.members.filter { $0.standing == .active }.count == 3)
            try await pc.core.close()
            try await tablet.core.close()
        }
    }

    @Test
    func anotherDeviceDoingItAlarmsThisMacUntilTheUserAnswers() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            let mac = try await Bed.mac()
            let pc = try Bed.Peer("pc")
            let phrase = try Bed.upgrade(pc.core, seed: 63)
            try await Bed.add(mac, to: pc.core)
            let tablet = try Bed.Peer("tablet")
            try await Bed.add(tablet.core, to: pc.core)
            try Bed.link(mac, tablet.core)
            account.refresh()
            #expect(account.alarm == nil)

            let options = try tablet.core.checkpointOptions()
            _ = try tablet.core.makeMainDevice(
                phrase: phrase, options: options.id, keep: [tablet.key, mac.deviceKey()], peopleOut: [], rejoin: [])
            tablet.core.syncNow()
            try await Bed.waitUntil("the Mac hears of it") { try mac.accountStatus().admin == tablet.key }
            account.refresh()
            try await Bed.waitUntil("the alarm") { account.alarm != nil }
            let alarm = try #require(account.alarm)
            #expect(alarm.writer == tablet.key)
            #expect(alarm.dropped == [pc.key])
            let text = SyncAlarmNotice.message(alarm) { $0 == tablet.key ? "Tablet" : "PC" }
            #expect(text.contains("Tablet") && text.contains("PC"))

            account.acknowledge(alarm)
            try await Bed.waitUntil("the alarm is over") { account.alarm == nil }
            #expect(try mac.accountStatus().checkpoint?.seen == true)
            try await pc.core.close()
            try await tablet.core.close()
        }
    }

    @Test
    func whatTheDevicesLeftOutDidIsShownAndNobodyIsTicked() {
        func change(_ device: String, _ who: String, _ what: DeviceDid, recent: Bool = false) -> CheckpointChange {
            CheckpointChange(device: device, principal: who, what: what, hadByMs: nil, recent: recent)
        }
        let options = CheckpointOptions(
            id: "o", devices: [],
            conversations: [
                CheckpointConversation(
                    scope: "one", alsoAs: [DeviceClaim(device: "lost", principal: "u:mallory")],
                    changes: [
                        change("lost", "u:bob", .letIn(role: .member), recent: true),
                        change("lost", "u:mallory", .letIn(role: .member)),
                        change("lost", "u:carol", .removed),
                        change("kept", "u:dave", .letIn(role: .member)),
                    ],
                    canGo: ["u:mallory", "u:bob"], canRejoin: false),
                CheckpointConversation(
                    scope: "two", alsoAs: [], changes: [change("lost", "u:me", .left)], canGo: [], canRejoin: true),
                CheckpointConversation(
                    scope: "three", alsoAs: [], changes: [change("kept", "u:erin", .letIn(role: .member))], canGo: [],
                    canRejoin: false),
            ])
        let chats = SyncRecovery.chats(options, keep: ["kept"])
        #expect(chats.map(\.scope) == ["one", "two"], "a chat only a kept device changed isn't asked about")
        #expect(chats[0].people.map(\.principal) == ["u:mallory", "u:bob"], "whoever calls the device theirs is first")
        #expect(chats[0].people.map(\.claimsDevice) == [true, false])
        #expect(chats[0].people.map(\.recent) == [false, true])
        #expect(chats[0].others.map(\.principal) == ["u:carol"])
        #expect(chats[1].leftBy == "lost" && chats[1].canRejoin)
        #expect(SyncRecovery.chats(options, keep: ["kept", "lost"]).isEmpty)
        #expect(SyncRecovery().peopleOut.isEmpty)
    }

    /// An account upgraded with a wallet has the root the wallet derives. Both its own words and the wallet's open it.
    @Test
    func theWalletsPhraseWorksForAnAccountMadeWithIt() throws {
        let master = Data((0..<32).map { UInt8($0) &+ 3 })
        let wallet = try MasterKeyMnemonic.mnemonic(forKey: master).joined(separator: " ")
        let root = SyncWalletLink.rootEntropy(masterKey: master)
        let own = try MasterKeyMnemonic.mnemonic(forKey: root).joined(separator: " ")
        #expect(SyncAccountPhrase.isComplete(wallet) && !SyncAccountPhrase.isComplete("one two"))
        #expect(SyncAccountPhrase.candidates(" " + wallet.uppercased()) == [wallet, own])

        var tried: [String] = []
        try SyncAccountPhrase.use(wallet) { phrase in
            tried.append(phrase)
            if phrase != own { throw SyncError.InvalidInput(code: SyncErrorCode.invalidInput, detail: "") }
        }
        #expect(tried == [wallet, own])
        // Any other failure isn't tried again with other words.
        tried = []
        #expect(throws: SyncError.self) {
            try SyncAccountPhrase.use(wallet) { phrase in
                tried.append(phrase)
                throw SyncError.InvalidInput(code: SyncErrorCode.optionsChanged, detail: "")
            }
        }
        #expect(tried == [wallet])
    }
}
