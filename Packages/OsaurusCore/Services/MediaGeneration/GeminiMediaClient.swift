//
//  GeminiMediaClient.swift
//  osaurus
//
//  Remote media client for Google Gemini image models (Nano Banana 3) via
//  `POST /models/{model}:generateContent`.
//

import Foundation

/// Derives `MediaModelInfo` catalog rows for discovered Gemini image models
/// (currently Nano Banana 3) so they participate in `MediaGenerationCoordinator`,
/// Model Defaults, Workflows, the `image` agent tool, and the HTTP image API.
enum GeminiMediaCatalog {
    static func mediaModels(
        for provider: RemoteProvider,
        discoveredModelIds: [String]
    ) -> [MediaModelInfo] {
        guard provider.providerType == .gemini else { return [] }
        var seen: Set<String> = []
        var models: [MediaModelInfo] = []
        for rawId in discoveredModelIds {
            let bare = GeminiReasoningContract.bareModelId(rawId)
            guard GeminiNanoBanana3ImageProfile.matches(modelId: bare),
                seen.insert(bare).inserted
            else { continue }
            models.append(
                MediaModelInfo(
                    target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: bare),
                    displayName: "Nano Banana 3",
                    providerName: provider.name,
                    kind: .image,
                    constraints: MediaModelConstraints(
                        aspectRatios: GeminiNanoBanana3ImageProfile.aspectRatios,
                        defaultAspectRatio: nil,
                        resolutions: GeminiNanoBanana3ImageProfile.resolutions,
                        defaultResolution: "1K",
                        backgrounds: GeminiNanoBanana3ImageProfile.backgrounds,
                        defaultBackground: "auto",
                        tasks: GeminiNanoBanana3ImageProfile.tasks,
                        thinkingLevels: GeminiNanoBanana3ImageProfile.thinkingLevels,
                        defaultThinkingLevel: "medium",
                        supportsImageEdit: true,
                        supportsUpscale: true,
                        supportsNegativePrompt: false,
                        maxSourceImages: GeminiNanoBanana3ImageProfile.maxSourceImages
                    ),
                    pricing: MediaModelPricing(
                        generation: MediaPrice(usd: 0.0336),
                        resolutions: [
                            "1K": MediaPrice(usd: 0.0336),
                            "2K": MediaPrice(usd: 0.0504),
                            "4K": MediaPrice(usd: 0.113),
                            "8K": MediaPrice(usd: 0.3402),
                        ]
                    ),
                    privacy: nil,
                    offline: false,
                    deprecatedAt: nil
                )
            )
        }
        return models
    }

    /// Filter out Gemini media-cataloged image models from chat/spawn model lists so
    /// the model picker exposes a single Image Composer entry rather than a duplicate
    /// plain-chat row (matching Venice's chat vs media separation).
    static func chatModelIds(from discoveredModelIds: [String]) -> [String] {
        discoveredModelIds.filter { rawId in
            let bare = GeminiReasoningContract.bareModelId(rawId)
            return !GeminiNanoBanana3ImageProfile.matches(modelId: bare)
        }
    }
}

actor GeminiMediaClient {
    private static let minTimeoutSeconds: TimeInterval = 300

    private let provider: RemoteProvider
    private let session: URLSession

    init(provider: RemoteProvider, session: URLSession? = nil) throws {
        guard provider.providerType == .gemini else {
            throw MediaGenerationError.providerUnavailable
        }
        self.provider = provider
        self.session = session ?? GlobalProxySettings.sharedSession()
    }

    func generateImage(_ request: MediaImageGenerationRequest) async throws -> [GeneratedMedia] {
        let count = max(1, request.count)
        let body = try Self.buildGenerateContentRequest(for: request)
        var allGenerated: [GeneratedMedia] = []
        for iteration in 0 ..< count {
            try Task.checkCancellation()
            let (data, http) = try await sendGenerateContent(model: request.target.modelID, body: body)
            let produced = try Self.decodeMediaResponse(
                data,
                httpStatus: http.statusCode,
                request: request,
                batchIndex: iteration,
                outputDirectory: OsaurusPaths.generatedImages()
            )
            allGenerated.append(contentsOf: produced)
        }
        return allGenerated
    }

    // MARK: - Request & Response Encoding (testable)

    static func buildGenerateContentRequest(
        for request: MediaImageGenerationRequest
    ) throws -> GeminiGenerateContentRequest {
        var parts: [GeminiPart] = []
        for source in request.sourceImages {
            parts.append(
                .inlineData(
                    GeminiInlineData(
                        mimeType: source.mimeType,
                        data: source.data.base64EncodedString()
                    )
                )
            )
        }

        let trimmedPrompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let wireTask = GeminiNanoBanana3ImageProfile.wireTask(for: request.task)
        if !trimmedPrompt.isEmpty {
            parts.append(.text(trimmedPrompt))
        } else if wireTask == "UPSCALE" {
            // Direct upsampling accepts an image without extra text, but adding
            // a short neutral prompt guarantees `parts` is always well-formed.
            if parts.isEmpty {
                throw MediaGenerationError.invalidRequest("Upscaling requires a source image.")
            }
        } else {
            throw MediaGenerationError.invalidRequest("A prompt is required.")
        }

        let rawBackground = GeminiNanoBanana3ImageProfile.wireBackground(for: request.background)
        if wireTask == "SVG_LAYERING" && rawBackground == "TRANSPARENT" {
            throw MediaGenerationError.invalidRequest(
                "Transparent background cannot be combined with Layered SVG mode."
            )
        }

        let effectiveAspectRatio: String? = {
            guard let ratio = request.aspectRatio?.trimmingCharacters(in: .whitespacesAndNewlines),
                !ratio.isEmpty, ratio.lowercased() != "auto"
            else { return nil }
            return ratio
        }()

        let effectiveImageSize: String? = {
            if let resolution = request.resolution?.trimmingCharacters(in: .whitespacesAndNewlines),
                !resolution.isEmpty, resolution.lowercased() != "auto"
            {
                return resolution
            }
            if let width = request.width, let height = request.height, width > 0, height > 0 {
                return "\(width)x\(height)"
            }
            return nil
        }()

        // Gemini Developer API `v1beta` `ImageConfig` defines only:
        // `aspectRatio`, `imageSize`, `background`, `task` (never `imageOutputOptions`).
        let imageConfig: GeminiImageConfig? = {
            guard
                effectiveAspectRatio != nil || effectiveImageSize != nil
                    || rawBackground != nil || wireTask != nil
            else { return nil }
            return GeminiImageConfig(
                aspectRatio: effectiveAspectRatio,
                imageSize: effectiveImageSize,
                background: rawBackground,
                task: wireTask
            )
        }()

        // Per Google's `v1beta` schema, leaving `responseFormat` unset returns
        // `image/png` automatically for `TRANSPARENT` and chooses the model default
        // otherwise. Only send `responseFormat.image.mimeType` when JPEG is explicitly
        // requested and compatible with the background mode.
        let responseFormat: GeminiResponseFormatConfig? = {
            if request.format == .jpeg && rawBackground != "TRANSPARENT" {
                return GeminiResponseFormatConfig(
                    image: GeminiImageResponseFormat(mimeType: "IMAGE_JPEG")
                )
            }
            return nil
        }()

        let thinkingConfig: GeminiThinkingConfig? = {
            guard wireTask != "UPSCALE" else { return nil }
            return GeminiNanoBanana3ImageProfile.wireThinkingLevel(for: request.thinkingLevel).map {
                GeminiThinkingConfig(thinkingLevel: $0)
            }
        }()

        // Nano Banana 3 rejects temperature, topP, topK, seed, maxOutputTokens,
        // and functionDeclarations with HTTP 400 — emit only supported fields.
        let generationConfig = GeminiGenerationConfig(
            temperature: nil,
            maxOutputTokens: nil,
            topP: nil,
            topK: nil,
            stopSequences: nil,
            responseModalities: ["IMAGE"],
            imageConfig: imageConfig,
            seed: nil,
            responseMimeType: nil,
            responseJsonSchema: nil,
            responseFormat: responseFormat,
            thinkingConfig: thinkingConfig
        )

        return GeminiGenerateContentRequest(
            contents: [GeminiContent(role: "user", parts: parts)],
            tools: nil,
            toolConfig: nil,
            systemInstruction: nil,
            generationConfig: generationConfig,
            safetySettings: nil
        )
    }

    static func decodeMediaResponse(
        _ data: Data,
        httpStatus: Int = 200,
        request: MediaImageGenerationRequest,
        batchIndex: Int = 0,
        outputDirectory: URL? = nil
    ) throws -> [GeneratedMedia] {
        let response: GeminiGenerateContentResponse
        do {
            response = try JSONDecoder().decode(GeminiGenerateContentResponse.self, from: data)
        } catch {
            throw MediaGenerationError.server(
                status: httpStatus,
                message: "Gemini returned an unreadable image response."
            )
        }

        if let finishReason = response.candidates?.first?.finishReason,
            finishReason == "SAFETY" || finishReason == "IMAGE_SAFETY" || finishReason == "PROHIBITED_CONTENT"
        {
            throw MediaGenerationError.contentPolicy(
                "Gemini blocked the image request (\(finishReason))."
            )
        }

        let parts = response.candidates?.first?.content?.parts ?? []
        let directory = outputDirectory ?? OsaurusPaths.generatedImages()
        let stemPrefix = "gemini-\(UUID().uuidString.lowercased())-\(batchIndex + 1)"

        var rasterResults: [GeneratedMedia] = []
        var svgResults: [GeneratedMedia] = []
        var partIndex = 0
        for part in parts {
            if part.thought == true { continue }
            guard case .inlineData(let inlineData) = part.content else { continue }
            guard let bytes = Data(base64Encoded: inlineData.data, options: .ignoreUnknownCharacters) else {
                throw MediaGenerationError.server(
                    status: httpStatus,
                    message: "Gemini returned image data that could not be decoded."
                )
            }

            let lowerMime = inlineData.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            partIndex += 1
            if lowerMime.hasPrefix("image/svg+xml") {
                try MediaFileValidation.validateSVG(bytes)
                let url = try persist(
                    bytes,
                    directory: directory,
                    extension: "svg",
                    stem: "\(stemPrefix)-\(partIndex)"
                )
                svgResults.append(
                    GeneratedMedia(
                        url: url,
                        mimeType: "image/svg+xml",
                        modelID: request.target.modelID,
                        kind: .image
                    )
                )
            } else {
                let detectedFormat = try MediaFileValidation.detectImageFormat(bytes)
                let url = try persist(
                    bytes,
                    directory: directory,
                    extension: detectedFormat.rawValue,
                    stem: "\(stemPrefix)-\(partIndex)"
                )
                rasterResults.append(
                    GeneratedMedia(
                        url: url,
                        mimeType: "image/\(detectedFormat.rawValue)",
                        modelID: request.target.modelID,
                        kind: .image
                    )
                )
            }
        }
        // Order raster previews ahead of SVG layers so consumers inspecting
        // `results.first` render the flattened PNG preview while still keeping
        // the layered `.svg` artifact attached.
        let results = rasterResults + svgResults

        guard !results.isEmpty else {
            // Surface any explanatory text the model returned instead of an image.
            let textHint = parts.compactMap { part -> String? in
                guard part.thought != true, case .text(let text) = part.content else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }.joined(separator: " ")
            if !textHint.isEmpty {
                throw MediaGenerationError.server(status: httpStatus, message: textHint)
            }
            throw MediaGenerationError.invalidResponse
        }
        return results
    }

    // MARK: - Networking

    private func sendGenerateContent(
        model: String,
        body: GeminiGenerateContentRequest
    ) async throws -> (Data, HTTPURLResponse) {
        let bareModel = GeminiReasoningContract.bareModelId(
            model.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !bareModel.isEmpty else {
            throw MediaGenerationError.invalidTarget
        }
        let endpoint = "/models/\(bareModel):generateContent"
        guard let url = provider.url(for: endpoint) else {
            throw MediaGenerationError.providerUnavailable
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval =
            provider.disableTimeout
            ? RemoteProvider.unboundedTimeout
            : max(provider.timeout, Self.minTimeoutSeconds)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in await provider.resolvedHeadersOffMainActor()
        where RemoteProviderService.isSafeHeader(name: name, value: value) {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        urlRequest.httpBody = try JSONEncoder.osaurusCanonical(prettyPrinted: false).encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MediaGenerationError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw MediaGenerationError.invalidResponse
        }
        try Self.validateHTTP(data: data, response: http)
        return (data, http)
    }

    static func validateHTTP(data: Data, response: HTTPURLResponse) throws {
        guard !(200 ..< 300).contains(response.statusCode) else { return }
        let message: String
        if let err = try? JSONDecoder().decode(GeminiErrorResponse.self, from: data) {
            message = err.error.message
        } else {
            message = HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
        }
        switch response.statusCode {
        case 401:
            throw MediaGenerationError.authenticationRequired
        case 403:
            throw MediaGenerationError.server(status: 403, message: message)
        case 400:
            throw MediaGenerationError.invalidRequest(message)
        default:
            throw MediaGenerationError.server(status: response.statusCode, message: message)
        }
    }

    private static func persist(
        _ data: Data,
        directory: URL,
        extension fileExtension: String,
        stem: String
    ) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeStem = MediaFileValidation.safeFileComponent(
            stem,
            fallback: UUID().uuidString.lowercased()
        )
        let url = directory.appendingPathComponent("\(safeStem).\(fileExtension)")
        try data.write(to: url, options: .atomic)
        return url
    }
}
