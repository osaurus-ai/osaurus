//
//  SyncPrivacySettingsTests.swift
//  OsaurusCoreTests
//
//  The Privacy Filter page's switches from the iPhone (`privacy_settings`).
//

import Foundation
import Testing

@testable import OsaurusCore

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

    @Test("a switch left out stays as it was")
    func partial() async {
        await isolated {
            var config = PrivacyFilterStore.snapshot()
            config.enabled = false
            config.skipCodeBlocks = false
            PrivacyFilterStore.save(config)
            OsaurusRouter.setEncryptedChatEnabled(true)

            var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .setPrivacy, requestedMs: 1)
            request.privacyEnabled = true
            let result = await SyncManageFeed.perform(request)
            #expect(result.ok)
            let expected = SyncDeviceFeedContract.PrivacySettings(
                enabled: true, skipCodeBlocks: false, encryptedChat: true)
            #expect(
                result.data
                    == .object(["enabled": .bool(true), "skipCodeBlocks": .bool(false), "encryptedChat": .bool(true)]))
            #expect(SyncPrivacySettings.current() == expected)
            #expect(PrivacyFilterStore.snapshot().customRules == config.customRules)

            request.encryptedChat = false
            request.privacyEnabled = nil
            #expect(await SyncManageFeed.perform(request).ok)
            #expect(!OsaurusRouter.isEncryptedChatEnabled)
            #expect(PrivacyFilterStore.snapshot().enabled)
        }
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
                device: "d", agents: [], models: [], privacy: SyncPrivacySettings.current())
            #expect(state.privacy == SyncPrivacySettings.current())
        }
    }
}
