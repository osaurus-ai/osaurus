//
//  MiniMaxAndKreaMediaClientTests.swift
//  OsaurusCoreTests
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("MiniMax H3 & Krea Media Clients")
struct MiniMaxAndKreaMediaClientTests {

    private func makeMiniMaxProvider() -> RemoteProvider {
        RemoteProvider(
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            name: "MiniMax",
            host: "api.minimax.io",
            providerProtocol: .https,
            port: nil,
            basePath: "/v1",
            providerType: .openaiLegacy
        )
    }

    private func makeKreaProvider() -> RemoteProvider {
        RemoteProvider(
            id: UUID(uuidString: "66666666-7777-8888-9999-aaaaaaaaaaaa")!,
            name: "Krea",
            host: "api.krea.ai",
            providerProtocol: .https,
            port: nil,
            basePath: "",
            providerType: .openaiLegacy
        )
    }

    @Test("MiniMax catalog publishes H3 image, H3 video, and Turbo/Highspeed tiers")
    func miniMaxCatalogPublishesH3AndTurboTiers() {
        let provider = makeMiniMaxProvider()
        #expect(RemoteProviderService.isMiniMaxProvider(provider))
        let models = MiniMaxMediaCatalog.mediaModels(for: provider)
        let ids = Set(models.map(\.target.modelID))
        #expect(ids.contains("MiniMax-H3"))
        #expect(ids.contains("MiniMax-H3-Max-Turbo"))
        #expect(ids.contains("MiniMax-H3-Highspeed"))
        #expect(ids.contains("MiniMax-H3-Image"))
        #expect(ids.contains("MiniMax-H3-Image-Highspeed"))
        #expect(ids.contains("MiniMax-Hailuo-2.3"))
        #expect(ids.contains("MiniMax-Hailuo-2.3-Fast"))
        #expect(models.allSatisfy { $0.constraints.supportsTurbo })

        let chatFiltered = MiniMaxMediaCatalog.chatModelIds(from: [
            "MiniMax-M2.5", "MiniMax-H3", "MiniMax-H3-Image", "MiniMax-Hailuo-2.3-Fast",
        ])
        #expect(chatFiltered == ["MiniMax-M2.5"])
    }

    @Test("MiniMax turbo mapping switches standard H3 models to Turbo/Highspeed tiers")
    func miniMaxTurboModelMapping() {
        let provider = makeMiniMaxProvider()
        let imgReq = MediaImageGenerationRequest(
            target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "MiniMax-H3-Image"),
            prompt: "editorial portrait in golden hour",
            count: 1,
            format: .png,
            turbo: true
        )
        #expect(MiniMaxMediaClient.effectiveImageModel(for: imgReq) == "MiniMax-H3-Image-Highspeed")

        let vidReq = MediaVideoGenerationRequest(
            target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "MiniMax-H3"),
            prompt: "drone shot over cedar rooftops at dusk",
            duration: "6",
            turbo: true
        )
        #expect(MiniMaxMediaClient.effectiveVideoModel(for: vidReq) == "MiniMax-H3-Max-Turbo")

        let hailuoReq = MediaVideoGenerationRequest(
            target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "MiniMax-Hailuo-2.3"),
            prompt: "waves crashing on basalt rocks",
            duration: "6",
            turbo: true
        )
        #expect(MiniMaxMediaClient.effectiveVideoModel(for: hailuoReq) == "MiniMax-Hailuo-2.3-Fast")
    }

    @Test("MiniMax image payload builds T2I and multi-reference Image Edit with full params")
    func miniMaxImagePayloads() throws {
        let provider = makeMiniMaxProvider()
        let t2i = MediaImageGenerationRequest(
            target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "MiniMax-H3-Image"),
            prompt: "architectural greenhouse in winter mist",
            aspectRatio: "16:9",
            resolution: "4K",
            seed: 42,
            count: 2,
            format: .webp,
            turbo: true,
            promptOptimizer: true,
            aigcWatermark: false
        )
        let (t2iPath, t2iBody) = try MiniMaxMediaClient.buildImagePayload(for: t2i)
        #expect(t2iPath == "/images/generations")
        #expect(t2iBody["model"] as? String == "MiniMax-H3-Image-Highspeed")
        #expect(t2iBody["aspect_ratio"] as? String == "16:9")
        #expect(t2iBody["area"] as? String == "4K")
        #expect(t2iBody["seed"] as? Int == 42)
        #expect(t2iBody["n"] as? Int == 2)
        #expect(t2iBody["output_format"] as? String == "webp")
        #expect(t2iBody["prompt_optimizer"] as? Bool == true)
        #expect(t2iBody["aigc_watermark"] as? Bool == false)

        let ref1 = MediaSourceImage(data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
        let ref2 = MediaSourceImage(data: Data([0xFF, 0xD8, 0xFF, 0xE0]), mimeType: "image/jpeg")
        let edit = MediaImageGenerationRequest(
            target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "MiniMax-H3-Image"),
            prompt: "relight in warm lantern glow",
            width: 1024,
            height: 768,
            sourceImages: [ref1, ref2],
            count: 1,
            format: .png,
            strength: 0.65
        )
        let (editPath, editBody) = try MiniMaxMediaClient.buildImagePayload(for: edit)
        #expect(editPath == "/images/edits")
        #expect(editBody["size"] as? String == "1024x768")
        #expect(editBody["aspect_ratio"] == nil)
        #expect((editBody["images"] as? [String])?.count == 2)
        #expect((editBody["image"] as? String)?.hasPrefix("data:image/png;base64,") == true)
        #expect(editBody["strength"] as? Double == 0.65)
    }

    @Test("MiniMax video payload supports first/last frame I2V, omni-modal refs, audio, and turbo")
    func miniMaxVideoPayload() throws {
        let provider = makeMiniMaxProvider()
        let firstBytes = Data([0x89, 0x50, 0x4E, 0x47])
        let lastBytes = Data([0xFF, 0xD8, 0xFF, 0xE0])
        let keyframeReq = MediaVideoGenerationRequest(
            target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "MiniMax-H3"),
            prompt: "camera pans around snow-covered cedar pagoda",
            sourceImage: firstBytes,
            sourceImageMIMEType: "image/png",
            lastFrameImage: lastBytes,
            lastFrameImageMIMEType: "image/jpeg",
            duration: "8s",
            aspectRatio: "16:9",
            resolution: "1080p",
            audio: true,
            turbo: true,
            promptOptimizer: true,
            aigcWatermark: false
        )
        let kfBody = try MiniMaxMediaClient.buildVideoPayload(for: keyframeReq)
        #expect(kfBody["model"] as? String == "MiniMax-H3-Max-Turbo")
        #expect(kfBody["duration"] as? Int == 8)
        #expect(kfBody["resolution"] as? String == "1080P")
        #expect(kfBody["aspect_ratio"] as? String == "16:9")
        #expect((kfBody["first_frame_image"] as? String)?.hasPrefix("data:image/png;base64,") == true)
        #expect((kfBody["last_frame_image"] as? String)?.hasPrefix("data:image/jpeg;base64,") == true)
        #expect(kfBody["generate_audio"] as? Bool == true)
        #expect(kfBody["prompt_optimizer"] as? Bool == true)
        #expect(kfBody["aigc_watermark"] as? Bool == false)

        // Omni-modal reference mode (mutually exclusive with first/last keyframes).
        let refImg = MediaSourceImage(data: Data([1, 2, 3, 4]), mimeType: "image/png")
        let omniReq = MediaVideoGenerationRequest(
            target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "MiniMax-H3"),
            prompt: "same temple courtyard with snowfall",
            referenceImages: [refImg],
            referenceVideoURLs: ["https://example.com/motion.mp4"],
            referenceAudioURLs: ["https://example.com/chime.wav"],
            duration: "6",
            resolution: "2K"
        )
        let omniBody = try MiniMaxMediaClient.buildVideoPayload(for: omniReq)
        #expect(omniBody["model"] as? String == "MiniMax-H3")
        #expect(omniBody["first_frame_image"] == nil)
        #expect((omniBody["reference_image_urls"] as? [String])?.count == 1)
        #expect(omniBody["reference_video_urls"] as? [String] == ["https://example.com/motion.mp4"])
        #expect(omniBody["reference_audio_urls"] as? [String] == ["https://example.com/chime.wav"])
    }

    @Test("Krea catalog, turbo mapping, and full Krea 2 image/video payloads")
    func kreaCatalogAndPayloads() throws {
        let provider = makeKreaProvider()
        #expect(RemoteProviderService.isKreaProvider(provider))
        let models = KreaMediaCatalog.mediaModels(for: provider)
        let ids = Set(models.map(\.target.modelID))
        #expect(ids.contains("krea-2"))
        #expect(ids.contains("krea-2/medium-turbo"))
        #expect(ids.contains("krea-video"))
        #expect(ids.contains("krea-video-turbo"))

        let imgReq = MediaImageGenerationRequest(
            target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "krea-2"),
            prompt: "cinematic misty harbor at sunrise",
            aspectRatio: "2.35:1",
            resolution: "2K",
            seed: 99,
            count: 1,
            format: .png,
            turbo: true,
            creativity: "high",
            intensity: 7,
            complexity: 8,
            movement: 5,
            styleReferences: ["https://example.com/style.png"]
        )
        let (imgPath, imgBody) = try KreaMediaClient.buildImagePayload(for: imgReq)
        #expect(imgPath == "/generate/image/krea/krea-2/medium-turbo")
        #expect(imgBody["aspect_ratio"] as? String == "2.35:1")
        #expect(imgBody["resolution"] as? String == "2K")
        #expect(imgBody["creativity"] as? String == "high")
        #expect(imgBody["intensity"] as? Int == 7)
        #expect(imgBody["complexity"] as? Int == 8)
        #expect(imgBody["movement"] as? Int == 5)
        let styleRefs = imgBody["image_style_references"] as? [[String: Any]]
        #expect(styleRefs?.count == 1)
        #expect(styleRefs?.first?["url"] as? String == "https://example.com/style.png")

        let vidReq = MediaVideoGenerationRequest(
            target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "krea-video"),
            prompt: "aurora rippling over fjord",
            duration: "5",
            aspectRatio: "16:9",
            resolution: "1080p",
            turbo: true
        )
        let vidBody = try KreaMediaClient.buildVideoPayload(for: vidReq)
        #expect(KreaMediaClient.effectiveVideoModel(for: vidReq) == "krea-video-turbo")
        #expect(vidBody["duration"] as? Int == 5)
        #expect(vidBody["aspect_ratio"] as? String == "16:9")
        #expect(vidBody["resolution"] as? String == "1080p")
    }

    @Test("HTTP DTOs decode turbo, remote edit target, and MiniMax/Krea fields cleanly")
    func httpDTOsDecodeNewMediaFields() throws {
        let providerID = "11111111-2222-3333-4444-555555555555"
        let editJSON = """
        {
          "target": {"backend": "remote_provider", "provider_id": "\(providerID)", "model": "MiniMax-H3-Image"},
          "prompt": "make it twilight",
          "image": "data:image/png;base64,iVBORw0KGgo=",
          "turbo": true,
          "strength": 0.5,
          "prompt_optimizer": true,
          "aigc_watermark": false,
          "creativity": "medium",
          "intensity": 6,
          "allow_remote_media_spend": true
        }
        """
        let editDTO = try JSONDecoder().decode(ImageEditRequestDTO.self, from: Data(editJSON.utf8))
        #expect(editDTO.target?.target()?.modelID == "MiniMax-H3-Image")
        #expect(editDTO.turbo == true)
        #expect(editDTO.prompt_optimizer == true)
        #expect(editDTO.aigc_watermark == false)
        #expect(editDTO.creativity == "medium")
        #expect(editDTO.intensity == 6)
        #expect(editDTO.allow_remote_media_spend == true)

        let videoJSON = """
        {
          "target": {"backend": "remote_provider", "provider_id": "\(providerID)", "model": "MiniMax-H3"},
          "prompt": "snowfall",
          "duration": "6",
          "resolution": "1080P",
          "turbo": true,
          "prompt_optimizer": false,
          "aigc_watermark": false,
          "reference_videos": ["https://example.com/ref.mp4"],
          "reference_audios": ["https://example.com/ref.wav"],
          "allow_remote_media_spend": true
        }
        """
        let videoDTO = try JSONDecoder().decode(VideoGenerationRequestDTO.self, from: Data(videoJSON.utf8))
        let videoReq = try #require(videoDTO.request())
        #expect(videoReq.turbo == true)
        #expect(videoReq.promptOptimizer == false)
        #expect(videoReq.aigcWatermark == false)
        #expect(videoReq.referenceVideoURLs == ["https://example.com/ref.mp4"])
        #expect(videoReq.referenceAudioURLs == ["https://example.com/ref.wav"])
    }
}
