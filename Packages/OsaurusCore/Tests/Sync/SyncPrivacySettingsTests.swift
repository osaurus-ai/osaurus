//
//  SyncPrivacySettingsTests.swift
//  OsaurusCoreTests
//
//  The Privacy Filter page's switches from the iPhone (`privacy_settings`).
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

extension SyncMacHookTests {
    @Suite(.serialized)
    @MainActor
    struct SyncPrivacySettingsTests {

        /// A private privacy store and the encrypted-chat default put back after `body`.
        private func isolated(_ body: () async throws -> Void) async rethrows {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            PrivacyFilterStore.setOverrideDirectory(dir)
            let encrypted = UserDefaults.standard.object(forKey: OsaurusRouter.encryptedChatDefaultsKey)
            defer {
                PrivacyFilterStore.setOverrideDirectory(nil)
                try? FileManager.default.removeItem(at: dir)
                UserDefaults.standard.set(encrypted, forKey: OsaurusRouter.encryptedChatDefaultsKey)
            }
            try await body()
        }

        @Test("the Mac lists the flag, and both ops need a signed request")
        func flagsAndSigning() {
            #expect(SyncDeviceFeedContract.features.contains("privacy_settings"))
            #expect(SyncManageFeed.needsSignedRequest(.setPrivacy))
            #expect(SyncManageFeed.needsSignedRequest(.forgetRedactions))
        }

        @Test("setPrivacy decodes its switches")
        func decodes() throws {
            let json = #"{"id":"r1","op":"setPrivacy","privacyEnabled":true,"encryptedChat":false,"requestedMs":1}"#
            let request = try JSONDecoder().decode(SyncDeviceFeedContract.ManageRequest.self, from: Data(json.utf8))
            #expect(request.op == .setPrivacy)
            #expect(request.privacyEnabled == true)
            #expect(request.skipCodeBlocks == nil)
            #expect(request.encryptedChat == false)
        }

        /// Requests as signed by a device of `role`; the Mac's confirmations and notices captured instead of shown.
        @MainActor
        private final class Mac {
            var asked: [SyncMacConfirmation.Request] = []
            var notices: [(title: String, message: String)] = []
        }

        private func asDevice(_ role: SyncRequester?, _ body: (Mac) async throws -> Void) async rethrows {
            let mac = Mac()
            SyncRequester.resolve = { _ in role }
            SyncMacConfirmation.present = { mac.asked.append($0) }
            SyncPrivacySettings.notify = { mac.notices.append(($0, $1)) }
            defer {
                SyncRequester.resolve = { SyncRequester.live($0) }
                SyncMacConfirmation._resetForTesting()
                SyncPrivacySettings._resetForTesting()
            }
            try await isolated { try await body(mac) }
        }

        private func set(_ protections: SyncDeviceFeedContract.PrivacySettings) {
            var config = PrivacyFilterStore.snapshot()
            config.enabled = protections.enabled
            config.skipCodeBlocks = protections.skipCodeBlocks
            PrivacyFilterStore.save(config)
            OsaurusRouter.setEncryptedChatEnabled(protections.encryptedChat)
        }

        private static let unprotected = SyncDeviceFeedContract.PrivacySettings(
            enabled: false,
            skipCodeBlocks: true,
            encryptedChat: false
        )
        private static let protected = SyncDeviceFeedContract.PrivacySettings(
            enabled: true,
            skipCodeBlocks: false,
            encryptedChat: true
        )

        @Test("turning protections on is done at once, from a Member too, and a switch left out stays as it was")
        func onIsAllowed() async {
            await asDevice(.member) { mac in
                set(Self.unprotected)
                let rules = PrivacyFilterStore.snapshot().customRules

                var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .setPrivacy, requestedMs: 1)
                request.privacyEnabled = true
                let result = await SyncManageFeed.perform(request, device: "aa11")
                #expect(result.ok)
                #expect(
                    result.data
                        == .object([
                            "enabled": .bool(true), "skipCodeBlocks": .bool(true), "encryptedChat": .bool(false),
                        ])
                )
                #expect(PrivacyFilterStore.snapshot().customRules == rules)

                request.privacyEnabled = nil
                request.skipCodeBlocks = false
                request.encryptedChat = true
                #expect(await SyncManageFeed.perform(request, device: "aa11").ok)
                #expect(SyncPrivacySettings.current() == Self.protected)
                #expect(mac.asked.isEmpty)
                #expect(mac.notices.isEmpty)
            }
        }

        @Test("turning a protection off from an Admin waits for the Mac's confirmation, then says which device did it")
        func offFromAnAdminNeedsTheMac() async throws {
            try await asDevice(.admin) { mac in
                set(Self.protected)
                var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .setPrivacy, requestedMs: 1)
                request.privacyEnabled = false
                let result = await SyncManageFeed.perform(request, device: "aa11")
                #expect(!result.ok)
                #expect(result.error == "confirm_on_mac")
                #expect(SyncPrivacySettings.current() == Self.protected)

                let asked = try #require(mac.asked.first)
                #expect(mac.asked.count == 1)
                #expect(asked.title.contains("Privacy Filter"))
                #expect(asked.allowTitle == "Turn Off")
                #expect(mac.notices.isEmpty)

                asked.onAllow()
                #expect(!PrivacyFilterStore.snapshot().enabled)
                #expect(OsaurusRouter.isEncryptedChatEnabled)
                let notice = try #require(mac.notices.first)
                #expect(notice.title.contains("turned off the Privacy Filter"))
            }
        }

        @Test("encrypted chats and Skip Code Blocks are protections too")
        func everyProtectionNeedsTheMac() async throws {
            try await asDevice(.unroled) { mac in
                set(Self.protected)
                var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .setPrivacy, requestedMs: 1)
                request.encryptedChat = false
                #expect(await SyncManageFeed.perform(request, device: "aa11").error == "confirm_on_mac")
                request.encryptedChat = nil
                request.skipCodeBlocks = true
                #expect(await SyncManageFeed.perform(request, device: "aa11").error == "confirm_on_mac")
                #expect(SyncPrivacySettings.current() == Self.protected)
                #expect(mac.asked.count == 2)
                #expect(try #require(mac.asked.last).allowTitle == "Turn On")

                try #require(mac.asked.last).onAllow()
                #expect(PrivacyFilterStore.snapshot().skipCodeBlocks)
                #expect(try #require(mac.notices.last).title.contains("Skip Code Blocks"))
            }
        }

        @Test("turning a protection off from a Member is refused with why, and the Mac isn't asked")
        func offFromAMemberIsRefused() async {
            await asDevice(.member) { mac in
                set(Self.protected)
                var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .setPrivacy, requestedMs: 1)
                request.privacyEnabled = false
                request.encryptedChat = true
                let result = await SyncManageFeed.perform(request, device: "aa11")
                #expect(result.error == "admin_required")
                #expect(result.message?.contains("Admin") == true)
                #expect(SyncPrivacySettings.current() == Self.protected)
                #expect(mac.asked.isEmpty)
            }
        }

        @Test("a device no longer on the account can't ask, and one removed before the Mac confirms isn't obeyed")
        func removedDevices() async throws {
            try await asDevice(nil) { mac in
                set(Self.protected)
                var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .setPrivacy, requestedMs: 1)
                request.privacyEnabled = false
                #expect(await SyncManageFeed.perform(request, device: "aa11").error == "admin_required")
                #expect(mac.asked.isEmpty)

                SyncRequester.resolve = { _ in .admin }
                #expect(await SyncManageFeed.perform(request, device: "aa11").error == "confirm_on_mac")
                SyncRequester.resolve = { _ in nil }
                try #require(mac.asked.first).onAllow()
                #expect(PrivacyFilterStore.snapshot().enabled)
                #expect(mac.notices.isEmpty)
            }
        }

        @Test("roles come from the account: version 2 by role, a device without one or unknown as a Member")
        func requesterRoles() {
            func device(_ id: String, _ role: DeviceRole?, revoked: Bool = false, pending: Bool = false) -> Device {
                Device(
                    id: id,
                    user: "u",
                    name: id,
                    platform: "ios",
                    lastSeenMs: nil,
                    revoked: revoked,
                    isSelf: false,
                    role: role,
                    addedBy: nil,
                    addedMs: nil,
                    wipe: .notRemoved,
                    pending: pending
                )
            }
            let devices = [
                device("ad", .admin), device("me", .member), device("no", nil), device("gone", .admin, revoked: true),
                device("wait", .admin, pending: true),
            ]
            #expect(SyncRequester.of(device: "AD", devices: devices, isVersion2: true) == .admin)
            #expect(SyncRequester.of(device: "me", devices: devices, isVersion2: true) == .member)
            #expect(SyncRequester.of(device: "no", devices: devices, isVersion2: true) == .member)
            #expect(SyncRequester.of(device: "no", devices: devices, isVersion2: false) == .unroled)
            #expect(SyncRequester.of(device: "gone", devices: devices, isVersion2: true) == nil)
            #expect(SyncRequester.of(device: "wait", devices: devices, isVersion2: true) == nil)
            #expect(SyncRequester.of(device: "else", devices: devices, isVersion2: false) == nil)
            #expect(SyncRequester.of(device: nil, devices: devices, isVersion2: true) == .member)
        }

        @Test("what counts as taking a protection away")
        func lowered() {
            typealias Change = SyncPrivacySettings.Change
            let on = Self.protected
            #expect(
                SyncPrivacySettings.lowered(Change(enabled: true, skipCodeBlocks: false, encryptedChat: true), from: on)
                    == []
            )
            #expect(SyncPrivacySettings.lowered(Change(enabled: false), from: Self.unprotected) == [])
            #expect(
                SyncPrivacySettings.lowered(
                    Change(enabled: false, skipCodeBlocks: true, encryptedChat: false),
                    from: on
                )
                    == [.filter, .encryptedChat, .codeBlocks]
            )
            #expect(
                SyncPrivacySettings.plan(Change(enabled: false), current: on, requester: .admin)
                    == .confirmOnMac([.filter])
            )
            #expect(SyncPrivacySettings.plan(Change(enabled: false), current: on, requester: .member) == .refused)
            #expect(
                SyncPrivacySettings.plan(Change(enabled: true), current: Self.unprotected, requester: .member) == .apply
            )
        }

        @Test("setPrivacy naming no switch is refused")
        func empty() async {
            let request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .setPrivacy, requestedMs: 1)
            #expect(await SyncManageFeed.perform(request).error == "bad_request")
        }

        @Test("forgetRedactions succeeds")
        func forget() async {
            let request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .forgetRedactions, requestedMs: 1)
            #expect(await SyncManageFeed.perform(request).ok)
        }

        @Test("the manage state carries the switches")
        func inState() async {
            await isolated {
                let state = SyncManageFeed.state(
                    device: "d",
                    agents: [],
                    models: [],
                    privacy: SyncPrivacySettings.current()
                )
                #expect(state.privacy == SyncPrivacySettings.current())
            }
        }
    }
}
