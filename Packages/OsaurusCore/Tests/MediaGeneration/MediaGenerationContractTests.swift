import Foundation
import Testing

@testable import OsaurusCore

@Suite("Media generation contracts", .serialized)
struct MediaGenerationContractTests {
    @Test
    func veniceCatalogPartitionsChatImageAndSupportedVideoModels() throws {
        let providerID = UUID()
        let data = Data(
            """
            {
              "data": [
                {"id":"chat-model","type":"text","model_spec":{"name":"Chat","privacy":"private"}},
                {
                  "id":"image-model",
                  "type":"image",
                  "model_spec":{
                    "name":"Image",
                    "privacy":"private",
                    "constraints":{
                      "aspectRatios":["1:1","16:9"],
                      "defaultAspectRatio":"1:1",
                      "resolutions":["1K","2K"],
                      "defaultResolution":"1K",
                      "qualities":["low","high"],
                      "defaultQuality":"high",
                      "promptCharacterLimit":2048,
                      "steps":{"default":25,"max":50},
                      "widthHeightDivisor":8
                    },
                    "pricing":{"generation":{"usd":0.1,"diem":0.1}}
                  }
                },
                {
                  "id":"video-text",
                  "type":"video",
                  "model_spec":{
                    "name":"Video Text",
                    "privacy":"anonymized",
                    "constraints":{
                      "aspect_ratios":["16:9"],
                      "resolutions":["720p"],
                      "durations":["5s","10s"],
                      "model_type":"text-to-video",
                      "audio":true,
                      "audio_configurable":true,
                      "prompt_character_limit":1000
                    }
                  }
                },
                {
                  "id":"video-reference-to-video",
                  "type":"video",
                  "model_spec":{
                    "constraints":{
                      "model_type":"image-to-video",
                      "aspect_ratios":[],
                      "resolutions":[],
                      "durations":["5s"],
                      "audio":false,
                      "audio_configurable":false
                    }
                  }
                }
              ]
            }
            """.utf8
        )

        let discovery = try VeniceModelDiscovery.decode(
            data,
            providerID: providerID,
            providerName: "Venice"
        )

        #expect(discovery.chatModelIDs == ["chat-model"])
        #expect(discovery.mediaModels.count == 2)
        let image = try #require(discovery.mediaModels.first { $0.kind == .image })
        #expect(image.constraints.aspectRatios == ["1:1", "16:9"])
        #expect(image.constraints.defaultResolution == "1K")
        #expect(image.constraints.defaultSteps == 25)
        #expect(image.constraints.maxSteps == 50)
        #expect(image.constraints.dimensionDivisor == 8)
        let video = try #require(discovery.mediaModels.first { $0.kind == .textToVideo })
        #expect(video.constraints.durations == ["5s", "10s"])
        #expect(video.constraints.audioConfigurable)
        #expect(video.constraints.promptCharacterLimit == 1000)
        #expect(video.target == MediaModelTarget(backend: .remoteProvider(providerID), modelID: "video-text"))
    }

    @Test
    func legacyImageModelMigratesToLocalStableTarget() throws {
        let data = Data(#"{"defaultImageGenerationModelId":" legacy-image "}"#.utf8)
        let config = try JSONDecoder().decode(SubagentConfiguration.self, from: data)
        #expect(
            config.defaultImageGenerationTarget
                == MediaModelTarget(backend: .local, modelID: "legacy-image")
        )
    }

    @Test
    func typedHTTPMediaTargetsFailClosed() {
        let providerID = UUID()
        #expect(
            MediaTargetRequestDTO(
                backend: "remote_provider",
                provider_id: providerID,
                model: "video-model"
            ).target()
                == MediaModelTarget(backend: .remoteProvider(providerID), modelID: "video-model")
        )
        #expect(
            MediaTargetRequestDTO(
                backend: "remote_provider",
                provider_id: nil,
                model: "video-model"
            ).target() == nil
        )
        #expect(
            MediaTargetRequestDTO(
                backend: "unknown",
                provider_id: nil,
                model: "video-model"
            ).target() == nil
        )
    }

    @Test
    func oldComposerSettingsDecodeWithoutMediaFields() throws {
        let data = Data(
            """
            {"negativePrompt":"","steps":20,"guidance":3.5,"width":512,"height":512,"seed":"","strength":0.75}
            """.utf8
        )
        let settings = try JSONDecoder().decode(ImageComposerSettings.self, from: data)
        #expect(settings.aspectRatio == nil)
        #expect(settings.resolution == nil)
        #expect(settings.quality == nil)
        #expect(settings.duration == nil)
        #expect(settings.audio == nil)
    }

    @Test
    func cloudCatalogIgnoresUnknownOperations() throws {
        let data = Data(
            """
            {
              "version":"1",
              "models":[
                {
                  "id":"known",
                  "display_name":"Known",
                  "operation":"image",
                  "constraints":{},
                  "offline":false
                },
                {
                  "id":"future",
                  "display_name":"Future",
                  "operation":"audio",
                  "constraints":{},
                  "offline":false
                }
              ]
            }
            """.utf8
        )
        let response = try JSONDecoder().decode(CloudMediaCatalogResponse.self, from: data)
        #expect(response.models.compactMap(\.modelInfo).map(\.target.modelID) == ["known"])
    }

    @Test
    func cloudCatalogPreservesSparsePricingConstraintsAndCamelCaseVideoOperations() throws {
        let data = Data(
            """
            {
              "version":"1",
              "models":[{
                "id":"video-model",
                "display_name":"Video Model",
                "operation":"textToVideo",
                "constraints":{
                  "aspectRatios":["16:9","9:16"],
                  "durations":[5,10],
                  "steps":{"default":20,"max":50},
                  "supports_audio":true
                },
                "pricing":{"generation":{"usd":0.12}},
                "privacy":"anonymized",
                "offline":false
              }]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(CloudMediaCatalogResponse.self, from: data)
        let model = try #require(response.models.first?.modelInfo)
        #expect(model.kind == .textToVideo)
        #expect(model.constraints.aspectRatios == ["16:9", "9:16"])
        #expect(model.constraints.durations == ["5", "10"])
        #expect(model.constraints.defaultSteps == 20)
        #expect(model.constraints.maxSteps == 50)
        #expect(model.constraints.supportsAudio)
        #expect(model.constraints.audioConfigurable)
        #expect(model.pricing?.generation?.usd == 0.12)
        #expect(model.privacy == "anonymized")
    }

    @Test
    func durableVideoJobSurvivesStoreReinitialization() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-media-job-test-\(UUID().uuidString)", isDirectory: true)
        let file = root.appendingPathComponent("jobs.json")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let job = DurableMediaJob(
            id: id,
            backend: .osaurusCloud,
            providerID: nil,
            modelID: "video-model",
            kind: .textToVideo,
            queueID: "provider-job",
            downloadURL: nil,
            quoteUSD: 0.42,
            state: .queued,
            outputURL: nil,
            errorMessage: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        let first = MediaJobStore(fileURL: file)
        try await first.upsert(job)

        let restored = await MediaJobStore(fileURL: file).job(id: id)
        #expect(restored?.queueID == "provider-job")
        #expect(restored?.state == .queued)
        #expect(restored?.quoteUSD == 0.42)
    }

    @Test
    func veniceImageRequestOmitsUnsupportedFieldsAndUsesBearerHeader() async throws {
        try await StoragePathsTestLock.shared.run {
            let previous = OsaurusPaths.overrideRoot
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("osaurus-venice-image-\(UUID().uuidString)", isDirectory: true)
            OsaurusPaths.overrideRoot = root
            defer {
                VeniceMediaURLProtocol.handler = nil
                OsaurusPaths.overrideRoot = previous
                try? FileManager.default.removeItem(at: root)
            }
            VeniceMediaURLProtocol.handler = { request in
                #expect(request.url?.path == "/api/v1/image/generate")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-secret")
                let body = try requestBody(request)
                let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(json["model"] as? String == "image-model")
                #expect(json["aspect_ratio"] as? String == "16:9")
                #expect(json["resolution"] as? String == "2K")
                #expect(json["width"] == nil)
                #expect(json["height"] == nil)
                #expect(json["negative_prompt"] == nil)
                return (
                    200,
                    Data(
                        #"{"id":"image-request","images":["iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="]}"#
                            .utf8
                    ),
                    ["content-type": "application/json"]
                )
            }
            let client = try VeniceMediaClient(
                provider: Self.veniceProvider(),
                session: Self.mockSession()
            )
            let media = try await client.generateImage(
                MediaImageGenerationRequest(
                    target: MediaModelTarget(backend: .remoteProvider(UUID()), modelID: "image-model"),
                    prompt: "A lighthouse",
                    negativePrompt: nil,
                    width: nil,
                    height: nil,
                    aspectRatio: "16:9",
                    resolution: "2K",
                    quality: nil,
                    steps: nil,
                    guidance: nil,
                    seed: nil,
                    count: 1,
                    format: .png
                )
            )
            #expect(media.count == 1)
            #expect(
                try Data(contentsOf: media[0].url)
                    == Data(
                        base64Encoded:
                            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
                    )
            )
        }
    }

    @Test
    func veniceImageResponseUsesDetectedFormatAndDoesNotRequireProviderID() async throws {
        try await StoragePathsTestLock.shared.run {
            let previous = OsaurusPaths.overrideRoot
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("osaurus-venice-format-\(UUID().uuidString)", isDirectory: true)
            OsaurusPaths.overrideRoot = root
            defer {
                VeniceMediaURLProtocol.handler = nil
                OsaurusPaths.overrideRoot = previous
                try? FileManager.default.removeItem(at: root)
            }
            let webP = Data([
                0x52, 0x49, 0x46, 0x46,
                0x04, 0x00, 0x00, 0x00,
                0x57, 0x45, 0x42, 0x50,
            ])
            VeniceMediaURLProtocol.handler = { _ in
                let response = try JSONSerialization.data(
                    withJSONObject: ["images": [webP.base64EncodedString()]]
                )
                return (200, response, ["content-type": "application/json"])
            }
            let client = try VeniceMediaClient(
                provider: Self.veniceProvider(),
                session: Self.mockSession()
            )
            let media = try await client.generateImage(
                MediaImageGenerationRequest(
                    target: MediaModelTarget(backend: .remoteProvider(UUID()), modelID: "image-model"),
                    prompt: "A lighthouse",
                    negativePrompt: nil,
                    width: 1_024,
                    height: 1_024,
                    aspectRatio: nil,
                    resolution: nil,
                    quality: nil,
                    steps: nil,
                    guidance: nil,
                    seed: nil,
                    count: 1,
                    format: .png
                )
            )

            #expect(media.count == 1)
            #expect(media[0].mimeType == "image/webp")
            #expect(media[0].url.pathExtension == "webp")
            #expect(try Data(contentsOf: media[0].url) == webP)
        }
    }

    @Test
    func videoQuoteReceiptsAreBoundAndSingleUse() async throws {
        let store = MediaQuoteStore(lifetime: 60)
        let request = Self.videoRequest(duration: "5s")
        let receipt = await store.issue(for: request, quote: MediaVideoQuote(usd: 0.42))

        let quote = try await store.consume(token: receipt.token, for: request)
        #expect(quote.usd == 0.42)
        await #expect(throws: MediaGenerationError.self) {
            try await store.consume(token: receipt.token, for: request)
        }

        let mismatchReceipt = await store.issue(
            for: request,
            quote: MediaVideoQuote(usd: 0.42)
        )
        await #expect(throws: MediaGenerationError.self) {
            try await store.consume(
                token: mismatchReceipt.token,
                for: Self.videoRequest(duration: "10s")
            )
        }
    }

    @Test
    func remoteSourceImagePreservesMIMEAndRejectsFileURLs() throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let dataURL = "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
        let decoded = try #require(HTTPHandler.decodeImageInputWithMIME(dataURL))
        #expect(decoded.data == jpeg)
        #expect(decoded.mimeType == "image/jpeg")
        #expect(HTTPHandler.decodeImageInputWithMIME("file:///tmp/private.jpg") == nil)
        #expect(
            HTTPHandler.decodeImageInputWithMIME(
                "data:image/png;base64,\(jpeg.base64EncodedString())"
            ) == nil
        )
    }

    @Test
    func mediaValidationRejectsMislabeledProviderBytes() throws {
        #expect(throws: MediaGenerationError.self) {
            try MediaFileValidation.validateImage(Data("not an image".utf8), expectedFormat: .png)
        }
        var mp4 = Data([0, 0, 0, 24])
        mp4.append(Data("ftypisom".utf8))
        try MediaFileValidation.validateVideo(mp4)
    }

    @Test
    func veniceVideoQueueUsesOnlySelectedCatalogOptions() async throws {
        defer { VeniceMediaURLProtocol.handler = nil }
        VeniceMediaURLProtocol.handler = { request in
            #expect(request.url?.path == "/api/v1/video/queue")
            let body = try requestBody(request)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(json["model"] as? String == "video-model")
            #expect(json["duration"] as? String == "5s")
            #expect(json["resolution"] as? String == "720p")
            #expect(json["aspect_ratio"] == nil)
            #expect(json["audio"] == nil)
            #expect(json["image_url"] == nil)
            return (
                200,
                Data(#"{"model":"video-model","queue_id":"queue-1"}"#.utf8),
                ["content-type": "application/json"]
            )
        }
        let client = try VeniceMediaClient(
            provider: Self.veniceProvider(),
            session: Self.mockSession()
        )
        let queued = try await client.queueVideo(
            MediaVideoGenerationRequest(
                target: MediaModelTarget(backend: .remoteProvider(UUID()), modelID: "video-model"),
                prompt: "Ocean waves",
                negativePrompt: nil,
                sourceImage: nil,
                sourceImageMIMEType: nil,
                duration: "5s",
                aspectRatio: nil,
                resolution: "720p",
                audio: nil
            )
        )
        #expect(queued.queueID == "queue-1")
        #expect(queued.downloadURL == nil)
    }

    @Test
    func providerDiagnosticsRedactMediaCredentials() {
        let headers = RemoteProviderHeaderRedactor.redactedHeaders([
            "Authorization": "Bearer test-secret",
            "X-Request-ID": "safe-id",
        ])
        #expect(headers["Authorization"] == RemoteProviderHeaderRedactor.redactedValue)
        #expect(headers["X-Request-ID"] == "safe-id")
    }

    @Test
    func geminiMediaCatalogSynthesizesNanoBanana3WithFullConstraints() {
        let provider = RemoteProvider(
            name: "Google",
            host: "generativelanguage.googleapis.com",
            basePath: "/v1beta",
            authType: .none,
            providerType: .gemini
        )
        let catalog = GeminiMediaCatalog.mediaModels(
            for: provider,
            discoveredModelIds: ["gemini-3.8-flash", "gemini-nano-banana-3"]
        )
        #expect(catalog.count == 1)
        let nb3 = catalog[0]
        #expect(nb3.displayName == "Nano Banana 3")
        #expect(nb3.kind == .image)
        #expect(nb3.target == MediaModelTarget(backend: .remoteProvider(provider.id), modelID: "gemini-nano-banana-3"))
        #expect(nb3.constraints.aspectRatios.count == 14)
        #expect(nb3.constraints.resolutions == ["1K", "2K", "4K", "8K"])
        #expect(nb3.constraints.backgrounds == ["auto", "opaque", "transparent"])
        #expect(nb3.constraints.tasks == ["generate", "upscale", "svg_layering"])
        #expect(nb3.constraints.thinkingLevels == ["minimal", "medium", "high"])
        #expect(nb3.constraints.supportsImageEdit)
        #expect(nb3.constraints.supportsUpscale)
        #expect(!nb3.constraints.supportsNegativePrompt)
        #expect(nb3.constraints.maxSourceImages == 14)
        #expect(nb3.pricing?.minimumUSD == 0.0336)
        #expect(MediaFileValidation.maximumImageBytes >= 150 * 1_024 * 1_024)

        // Chat model list must filter out Nano Banana 3 so the picker never shows
        // a duplicate plain-chat row alongside the Image Composer media item.
        let discovered = ["models/gemini-nano-banana-3", "gemini-2.5-pro", "gemini-4-neon"]
        let chatOnly = GeminiMediaCatalog.chatModelIds(from: discovered)
        #expect(chatOnly == ["gemini-2.5-pro", "gemini-4-neon"])
        let prefixedMedia = GeminiMediaCatalog.mediaModels(for: provider, discoveredModelIds: discovered)
        #expect(prefixedMedia.count == 1)
        #expect(prefixedMedia[0].target.modelID == "gemini-nano-banana-3")
    }

    @Test
    func geminiMediaClientBuildsWireRequestAndDecodesSVGLayeringAndUpscale() throws {
        let providerID = UUID()
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        let target = MediaModelTarget(backend: .remoteProvider(providerID), modelID: "gemini-nano-banana-3")

        // Edit + transparent + thinking
        let editReq = MediaImageGenerationRequest(
            target: target,
            prompt: "Make background transparent",
            aspectRatio: "16:9",
            resolution: "4K",
            background: "transparent",
            thinkingLevel: "high",
            sourceImages: [MediaSourceImage(data: pngHeader, mimeType: "image/png")],
            count: 1,
            format: .png
        )
        let builtEdit = try GeminiMediaClient.buildGenerateContentRequest(for: editReq)
        #expect(builtEdit.tools == nil)
        #expect(builtEdit.generationConfig?.temperature == nil)
        #expect(builtEdit.generationConfig?.topP == nil)
        #expect(builtEdit.generationConfig?.seed == nil)
        #expect(builtEdit.generationConfig?.maxOutputTokens == nil)
        #expect(builtEdit.generationConfig?.imageConfig?.aspectRatio == "16:9")
        #expect(builtEdit.generationConfig?.imageConfig?.imageSize == "4K")
        #expect(builtEdit.generationConfig?.imageConfig?.background == "TRANSPARENT")
        #expect(builtEdit.generationConfig?.responseFormat == nil)
        #expect(builtEdit.generationConfig?.thinkingConfig?.thinkingLevel == "HIGH")
        #expect(builtEdit.contents.first?.parts.count == 2)  // inlineData + text

        // Encoded JSON must never contain `imageOutputOptions` (rejected by Gemini v1beta).
        let encodedEditData = try JSONEncoder.osaurusCanonical(prettyPrinted: false).encode(builtEdit)
        let encodedEditString = String(decoding: encodedEditData, as: UTF8.self)
        #expect(!encodedEditString.contains("imageOutputOptions"))

        // Explicit JPEG on opaque image encodes `v1beta` `responseFormat.image.mimeType = "IMAGE_JPEG"`.
        let jpegReq = MediaImageGenerationRequest(
            target: target,
            prompt: "A red apple",
            aspectRatio: "1:1",
            resolution: "1K",
            background: "opaque",
            count: 1,
            format: .jpeg
        )
        let builtJpeg = try GeminiMediaClient.buildGenerateContentRequest(for: jpegReq)
        #expect(builtJpeg.generationConfig?.responseFormat?.image?.mimeType == "IMAGE_JPEG")

        // Upscale omits thinkingLevel and sends task = "UPSCALE"
        let upscaleReq = MediaImageGenerationRequest(
            target: target,
            prompt: "",
            resolution: "8K",
            task: "upscale",
            thinkingLevel: "high",
            sourceImages: [MediaSourceImage(data: pngHeader, mimeType: "image/png")],
            count: 1,
            format: .png
        )
        let builtUpscale = try GeminiMediaClient.buildGenerateContentRequest(for: upscaleReq)
        #expect(builtUpscale.generationConfig?.imageConfig?.task == "UPSCALE")
        #expect(builtUpscale.generationConfig?.imageConfig?.imageSize == "8K")
        #expect(builtUpscale.generationConfig?.thinkingConfig == nil)

        // SVG_LAYERING decoding persists both .png preview (first) and .svg layers (second)
        let svgData = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><rect width=\"10\" height=\"10\"/></svg>".utf8)
        let responseJSON = Data(
            """
            {
              "candidates": [{
                "content": {
                  "role": "model",
                  "parts": [
                    { "inlineData": { "mimeType": "image/svg+xml", "data": "\(svgData.base64EncodedString())" } },
                    { "inlineData": { "mimeType": "image/png", "data": "\(pngHeader.base64EncodedString())" } }
                  ]
                }
              }]
            }
            """.utf8
        )
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("nb3-media-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let svgReq = MediaImageGenerationRequest(
            target: target, prompt: "Flat logo", task: "svg_layering", count: 1, format: .png
        )
        let outputs = try GeminiMediaClient.decodeMediaResponse(
            responseJSON,
            httpStatus: 200,
            request: svgReq,
            batchIndex: 0,
            outputDirectory: tempDir
        )
        #expect(outputs.count == 2)
        #expect(outputs[0].mimeType == "image/png")
        #expect(outputs[0].url.pathExtension == "png")
        #expect(outputs[1].mimeType == "image/svg+xml")
        #expect(outputs[1].url.pathExtension == "svg")
    }

    private static func veniceProvider() -> RemoteProvider {
        RemoteProvider(
            name: "Venice",
            host: "api.venice.ai",
            basePath: "/api/v1",
            customHeaders: ["Authorization": "Bearer test-secret"],
            authType: .none,
            providerType: .openaiLegacy
        )
    }

    private static func mockSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VeniceMediaURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static func videoRequest(duration: String) -> MediaVideoGenerationRequest {
        MediaVideoGenerationRequest(
            target: MediaModelTarget(backend: .osaurusCloud, modelID: "video-model"),
            prompt: "Ocean waves",
            negativePrompt: nil,
            sourceImage: nil,
            sourceImageMIMEType: nil,
            duration: duration,
            aspectRatio: "16:9",
            resolution: "720p",
            audio: false
        )
    }
}

private final class VeniceMediaURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Int, Data, [String: String]))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, data, headers) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func requestBody(_ request: URLRequest) throws -> Data {
    if let body = request.httpBody { return body }
    let stream = try #require(request.httpBodyStream)
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeContentData) }
        if count == 0 { break }
        data.append(buffer, count: count)
    }
    return data
}
