//
//  ModelSupportsImagesTests.swift
//  OsaurusCoreTests
//
//  The paired phone's `/models/picker` vision flag and the agent endpoints'
//  `supports_vision` use the desktop image gate. A remote model has no local
//  bundle, so the old local-only check reported it text-only and the phone
//  refused image attachments (#3205).
//

import Foundation
import Testing

@testable import OsaurusCore

struct ModelSupportsImagesTests {
    private let providerId = UUID()

    @Test func remoteChatModelWithoutCapabilityMetadataAcceptsImages() {
        let item = ModelPickerItem.fromRemoteModel(
            modelId: "custom/vendor/vision-model",
            providerName: "Custom",
            providerId: providerId
        )
        #expect(item.isVLM == false)
        #expect(ChatSession.modelSupportsImages(modelId: item.id, pickerItems: [item]))
    }

    @Test func remoteEmbeddingModelDoesNotAcceptImages() {
        let item = ModelPickerItem(
            id: "custom/vendor/embed-model",
            displayName: "embed-model",
            source: .remote(providerName: "Custom", providerId: providerId),
            isEmbedding: true
        )
        #expect(!ChatSession.modelSupportsImages(modelId: item.id, pickerItems: [item]))
    }

    @Test func unknownModelAndFoundationDoNotAcceptImages() {
        let item = ModelPickerItem.fromRemoteModel(
            modelId: "custom/vendor/vision-model",
            providerName: "Custom",
            providerId: providerId
        )
        #expect(!ChatSession.modelSupportsImages(modelId: "custom/vendor/missing", pickerItems: [item]))
        #expect(!ChatSession.modelSupportsImages(modelId: "foundation", pickerItems: [item]))
    }

    /// The composer's cache-only gate must agree with the authoritative gate
    /// for everything that has no local bundle to read.
    @Test func snapshotGateMatchesAuthoritativeGateWithoutLocalBundle() {
        let remote = ModelPickerItem.fromRemoteModel(
            modelId: "custom/vendor/vision-model",
            providerName: "Custom",
            providerId: providerId
        )
        let embedding = ModelPickerItem(
            id: "custom/vendor/embed-model",
            displayName: "embed-model",
            source: .remote(providerName: "Custom", providerId: providerId),
            isEmbedding: true
        )
        let items = [remote, embedding]
        for id in [remote.id, embedding.id, "custom/vendor/missing", "foundation"] {
            #expect(
                ChatSession.modelSupportsImagesSnapshot(modelId: id, pickerItems: items)
                    == ChatSession.modelSupportsImages(modelId: id, pickerItems: items)
            )
        }
    }

    /// APPLE-MACOS-2HT: the composer gate runs inside SwiftUI body getters on
    /// the main thread. With an empty cache it must return nil and leave the
    /// bundle read to the background queue, without reading the bundle itself.
    /// Once the authoritative (send-path) read fills the cache, it must agree.
    @Test func cachedCapabilitiesNeverReadBundleOnColdCache() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-2ht-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(ModelMediaCapabilities.cachedFrom(directory: directory) == nil)

        let authoritative = ModelMediaCapabilities.from(directory: directory, modelId: "test/2ht")
        let cached = try #require(ModelMediaCapabilities.cachedFrom(directory: directory))
        #expect(cached.supportsImage == authoritative.supportsImage)
        #expect(cached.supportsVideo == authoritative.supportsVideo)
        #expect(cached.supportsAudio == authoritative.supportsAudio)
    }
}
