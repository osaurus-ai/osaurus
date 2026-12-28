//
//  SyncAccountNoticesTests.swift
//  OsaurusCoreTests
//
//  A removal and an addition that a new device list never saw, against real
//  cores kept apart: what the notices say, removing again on the main device
//  only, and dismissing.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncAccountNoticesTests {
    private typealias Bed = SyncAccountBed

    /// The PC removes the tablet out of everybody's reach, while this Mac takes the PC's place and keeps the tablet.
    @Test
    func aRemovalTheNewListNeverSawCanBeMadeAgainOnTheMainDevice() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            let mac = try await Bed.mac()
            let pc = try Bed.Peer("pc")
            let tablet = try Bed.Peer("tablet", platform: .ios)
            let phrase = try Bed.upgrade(pc.core, seed: 71)
            try await Bed.add(mac, to: pc.core)
            try await Bed.add(tablet.core, to: pc.core)
            try await Bed.waitUntil("the Mac lists the tablet") {
                try mac.accountStatus().members.contains { $0.device == tablet.key }
            }
            let scope = try Bed.chat("Trip", in: mac)

            try await pc.core.close()
            try pc.reopen(online: false)
            _ = try pc.core.removeDevices(devices: [tablet.key])
            try await pc.core.close()

            let options = try mac.checkpointOptions()
            _ = try mac.makeMainDevice(
                phrase: phrase, options: options.id, keep: [mac.deviceKey(), pc.key, tablet.key], peopleOut: [],
                rejoin: [])
            try pc.reopen()
            try Bed.link(mac, pc.core)
            pc.core.syncNow()
            try await Bed.waitUntil("the Mac hears of the removal") { try !mac.accountStatus().unseenRemovals.isEmpty }
            account.refresh()
            try await Bed.waitUntil("the page has it") { account.accountStatus?.unseenRemovals.isEmpty == false }
            let removal = try #require(account.accountStatus?.unseenRemovals.first)
            #expect(removal.device == tablet.key && removal.author == pc.key)
            #expect(account.isMainDevice)
            #expect(SyncAccountNotices.offersRemoval(removal, isMainDevice: true) == removal.authorAdmin)
            #expect(!SyncAccountNotices.offersRemoval(removal, isMainDevice: false))
            #expect(try mac.accountStatus().members.first { $0.device == tablet.key }?.standing == .active)

            try await account.remove(key: tablet.key)
            #expect(try mac.accountStatus().members.first { $0.device == tablet.key }?.standing == .removed)
            #expect(account.chatsNotReached.isEmpty)
            #expect(try mac.conversation(scope: scope)?.messageCount == 1)
            account.dismiss(removal)
            try await Bed.waitUntil("the notice goes") { account.accountStatus?.unseenRemovals.isEmpty == true }
            try await pc.core.close()
            try await tablet.core.close()
        }
    }

    /// The PC adds a laptop while the tablet, out of reach, writes a new list. This Mac only watches.
    @Test
    func aDeviceAddedMeanwhileIsNamedAndNotAddedBack() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            let mac = try await Bed.mac()
            let pc = try Bed.Peer("pc")
            let tablet = try Bed.Peer("tablet", platform: .ios)
            let laptop = try Bed.Peer("laptop")
            let phrase = try Bed.upgrade(pc.core, seed: 72)
            try await Bed.add(mac, to: pc.core)
            try await Bed.add(tablet.core, to: pc.core)
            try await tablet.core.close()
            try tablet.reopen(online: false)
            try await Bed.add(laptop.core, to: pc.core)
            try await Bed.waitUntil("the Mac lists the laptop") {
                try mac.accountStatus().members.contains { $0.device == laptop.key }
            }

            let options = try tablet.core.checkpointOptions()
            _ = try tablet.core.makeMainDevice(
                phrase: phrase, options: options.id, keep: options.devices.map(\.device), peopleOut: [], rejoin: [])
            try await tablet.core.close()
            try tablet.reopen()
            try Bed.link(mac, tablet.core)
            tablet.core.syncNow()
            try await Bed.waitUntil("the Mac follows the new list") { try mac.accountStatus().admin == tablet.key }
            account.refresh()
            try await Bed.waitUntil("the page has it") { account.accountStatus?.unseenAdmissions.isEmpty == false }
            let admission = try #require(account.accountStatus?.unseenAdmissions.first)
            #expect(admission.device == laptop.key && admission.author == pc.key)
            #expect(try mac.accountStatus().members.first { $0.device == laptop.key }?.standing != .active)
            try await pc.core.close()
            try await tablet.core.close()
            try await laptop.core.close()
        }
    }
}
