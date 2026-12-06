//
//  PickerModelsEncryptionTests.swift
//  osaurusTests
//
//  `/models/picker` marks encrypted Osaurus Cloud models, lists them first in
//  their tab, and leaves `privacy` off them when the Privacy Filter passes
//  encrypted turns as written.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct PickerModelsEncryptionTests {
    private let router = ModelPickerItem.Source.remote(
        providerName: "Osaurus", providerId: RemoteProviderManager.osaurusRouterProviderId)

    private func item(_ id: String, encrypted: Bool) -> ModelPickerItem {
        ModelPickerItem(
            id: id, displayName: id, source: router, privacyLevel: encrypted ? .e2ee : nil,
            supportsEncryptedChat: encrypted, encryptedUpstreamModel: encrypted ? "upstream/\(id)" : nil)
    }

    private var items: [ModelPickerItem] {
        [item("osaurus/a-plain", encrypted: false), item("osaurus/z-sealed", encrypted: true)]
    }

    @Test func encryptedModelsComeFirstAndAreMarked() {
        let rows = HTTPHandler.pickerModels(
            items, allItems: items, privacyConfig: PrivacyFilterConfiguration(), encryptedChatEnabled: true)
        #expect(rows.map(\.id) == ["osaurus/z-sealed", "osaurus/a-plain"])
        #expect(rows.map(\.encrypted) == [true, false])
    }

    @Test func withEncryptionOffNothingIsMarked() {
        let rows = HTTPHandler.pickerModels(
            items, allItems: items, privacyConfig: PrivacyFilterConfiguration(), encryptedChatEnabled: false)
        #expect(rows.map(\.id) == ["osaurus/a-plain", "osaurus/z-sealed"])
        #expect(rows.allSatisfy { !$0.encrypted })
    }

    @Test func privacyIsAbsentForEncryptedModelsWhenTheFilterSkipsThem() {
        let off = PrivacyFilterConfiguration(enabled: true, confidentialModelPolicy: .off)
        let rows = HTTPHandler.pickerModels(items, allItems: items, privacyConfig: off, encryptedChatEnabled: true)
        #expect(rows.first { $0.id == "osaurus/z-sealed" }?.privacy == nil)
        #expect(rows.first { $0.id == "osaurus/a-plain" }?.privacy == "review")
    }

    @Test func privacyStaysWhenEncryptedTurnsAreStillFiltered() {
        let relaxed = PrivacyFilterConfiguration(enabled: true, confidentialModelPolicy: .relaxed)
        let rows = HTTPHandler.pickerModels(items, allItems: items, privacyConfig: relaxed, encryptedChatEnabled: true)
        #expect(rows.first { $0.id == "osaurus/z-sealed" }?.privacy == "review")
        let unencrypted = HTTPHandler.pickerModels(
            items, allItems: items, privacyConfig: PrivacyFilterConfiguration(enabled: true), encryptedChatEnabled: false)
        #expect(unencrypted.allSatisfy { $0.privacy == "review" })
    }
}
