//
//  SyncConflictEndTests.swift
//  OsaurusCoreTests
//
//  An account whose Mac and tablet were each made the main device while
//  apart, with real cores: keeping either list, a wrong phrase, and lists
//  that changed since they were shown.
//

import Foundation
import OsaurusRepository
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncConflictEndTests {
    private typealias Bed = SyncAccountBed

    @Test(arguments: [(UInt8(81), true), (82, false)])
    func keepingAListMakesItsDeviceTheMainOne(seed: UInt8, own: Bool) async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            let mac = try await Bed.mac()
            let pc = try Bed.Peer("pc")
            let tablet = try Bed.Peer("tablet", platform: .ios)
            let phrase = try Bed.upgrade(pc.core, seed: seed)
            try await Bed.add(mac, to: pc.core)
            try await Bed.add(tablet.core, to: pc.core)
            try await Bed.waitUntil("the Mac lists the tablet") {
                try mac.accountStatus().members.contains { $0.device == tablet.key }
            }
            let scope = try Bed.chat("Trip", in: mac)
            try await pc.core.close()
            try await tablet.core.close()
            try tablet.reopen(online: false)
            for core in [mac, tablet.core] {
                let options = try core.checkpointOptions()
                _ = try core.makeMainDevice(
                    phrase: phrase, options: options.id, keep: options.devices.map(\.device), peopleOut: [], rejoin: [])
            }
            try await tablet.core.close()
            try tablet.reopen()
            try Bed.link(mac, tablet.core)
            tablet.core.syncNow()
            try await Bed.waitUntil("the lists disagree") { try mac.accountStatus().inConflict }
            account.refresh()
            try await Bed.waitUntil("the page says so") { account.inConflict }

            let status = try #require(account.accountStatus)
            #expect(status.branches.count == 2)
            #expect(status.conflictCanEnd)
            let main = own ? mac.deviceKey() : tablet.key
            let branch = try #require(status.branches.first { $0.admin == main })
            #expect(SyncConflictEnd.refusal(branch, in: status) == nil)

            let other = try MasterKeyMnemonic.mnemonic(forKey: Data(repeating: 7, count: 32)).joined(separator: " ")
            let wrong = await SyncConflictEnd.keep(branch, of: status, phrase: other, core: mac)
            #expect(wrong == .failed(SyncAccountPhrase.wrong))
            #expect(try mac.accountStatus().inConflict)

            let kept = await SyncConflictEnd.keep(branch, of: status, phrase: phrase, core: mac)
            #expect(kept == .done(leftAsTheyWere: []))
            #expect(try !mac.accountStatus().inConflict)
            #expect(try mac.accountStatus().admin == main)
            #expect(try mac.conversation(scope: scope)?.messageCount == 1)

            // It is over: the lists shown before don't count any more.
            #expect(await SyncConflictEnd.keep(branch, of: status, phrase: phrase, core: mac) == .listsChanged)
            try await tablet.core.close()
        }
    }

    @Test
    func theWordsNameTheMainDeviceAndWhoIsOut() {
        var status = SyncAccountStatusSample.status
        let mine = AccountBranch(id: "a", root: "r", writer: "mac", admin: "mac", devices: ["mac", "me"], canKeep: true)
        let other = AccountBranch(id: "b", root: "r", writer: "pc", admin: "pc", devices: ["pc", "me"], canKeep: false)
        status.inConflict = true
        status.branches = [mine, other]
        #expect(SyncConflictEnd.out(keeping: mine, in: status) == ["pc"])
        #expect(SyncConflictEnd.title(keeping: mine) { $0.uppercased() } == "Make MAC the Main Device?")
        #expect(SyncConflictEnd.message(keeping: mine, in: status) { $0.uppercased() }.contains("account: PC."))
        #expect(SyncConflictEnd.refusal(mine, in: status) == nil)
        #expect(SyncConflictEnd.refusal(other, in: status)?.contains("open Osaurus on a device") == true)
        status.conflictCanEnd = false
        #expect(SyncConflictEnd.refusal(other, in: status) == nil, "the page says so once, for all of them")
    }
}
