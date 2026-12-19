//
//  MiniMaxMediaClient.swift
//  osaurus
//
//  Remote media client for MiniMax H3 / Hailuo video generation (`POST /v1/video_generation`,
//  `GET /v1/query/video_generation`, `GET /v1/files/retrieve`) and MiniMax H3 Image / Image Edit
//  (`POST /v1/images/generations`, `POST /v1/images/edits`), including Turbo / Highspeed tiers.
//

import Foundation

enum MiniMaxMediaCatalog {
    static let videoModels: [(id: String, name: String, isTurbo: Bool, resolutions: [String], durations: [String], maxRefs: Int)] = [
        ("MiniMax-H3", "MiniMax H3", false, ["768P", "1080P", "2K"], ["4", "5", "6", "8", "10", "12", "15"], 9),
        ("MiniMax-H3-Max-Turbo", "MiniMax H3 Max Turbo", true, ["480P", "768P", "1080P"], ["5", "6", "8", "10", "12", "15"], 2),
        ("MiniMax-H3-Highspeed", "MiniMax H3 Highspeed", true, ["480P", "768P", "1080P"], ["5", "6", "8", "10", "12", "15"], 2),
        ("MiniMax-Hailuo-2.3", "MiniMax Hailuo 2.3", false, ["768P", "1080P"], ["6", "10"], 2),
        ("MiniMax-Hailuo-2.3-Fast", "MiniMax Hailuo 2.3 Fast (Turbo)", true, ["768P", "1080P"], ["6", "10"], 2),
    ]

    static let imageModels: [(id: String, name: String, isTurbo: Bool, supportsEdit: Bool)] = [
        ("MiniMax-H3-Image", "MiniMax H3 Image", false, true),
        ("MiniMax-H3-Image-Highspeed", "MiniMax H3 Image Highspeed (Turbo)", true, true),
        ("image-01", "MiniMax Image-01", false, true),
    ]

    static func isMediaModelID(_ modelID: String) -> Bool {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("minimax-h3")
            || lower.hasPrefix("minimax-hailuo")
            || lower == "image-01"
            || lower.hasPrefix("image-01-")
    }

    static func mediaModels(for provider: RemoteProvider) -> [MediaModelInfo] {
        guard RemoteProviderService.isMiniMaxProvider(provider) else { return [] }
        var models: [MediaModelInfo] = []
        for entry in imageModels {
            models.append(
                MediaModelInfo(
                    target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: entry.id),
                    displayName: entry.name,
                    providerName: provider.name,
                    kind: .image,
                    constraints: MediaModelConstraints(
                        aspectRatios: ["1:1", "16:9", "9:16", "4:3", "3:4", "3:2", "2:3", "21:9"],
                        defaultAspectRatio: "1:1",
                        resolutions: ["1K", "2K", "4K"],
                        defaultResolution: "2K",
                        promptCharacterLimit: 32_000,
                        supportsImageEdit: entry.supportsEdit,
                        supportsUpscale: false,
                        supportsNegativePrompt: false,
                        maxSourceImages: 9,
                        supportsTurbo: true
                    ),
                    pricing: nil,
                    privacy: nil,
                    offline: false,
                    deprecatedAt: nil
                )
            )
        }
        for entry in videoModels {
            for kind in [MediaGenerationKind.textToVideo, MediaGenerationKind.imageToVideo] {
                models.append(
                    MediaModelInfo(
                        target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: entry.id),
                        displayName: entry.name,
                        providerName: provider.name,
                        kind: kind,
                        constraints: MediaModelConstraints(
                            aspectRatios: ["16:9", "9:16", "1:1", "21:9"],
                            defaultAspectRatio: "16:9",
                            resolutions: entry.resolutions,
                            defaultResolution: "768P",
                            durations: entry.durations,
                            promptCharacterLimit: 7_000,
                            supportsAudio: true,
                            audioConfigurable: true,
                            supportsImageEdit: false,
                            supportsUpscale: false,
                            supportsNegativePrompt: false,
                            maxSourceImages: entry.maxRefs,
                            supportsTurbo: true
                        ),
                        pricing: nil,
                        privacy: nil,
                        offline: false,
                        deprecatedAt: nil
                    )
                )
            }
        }
        return models
    }

    static func chatModelIds(from discoveredModelIds: [String]) -> [String] {
        discoveredModelIds.filter { !isMediaModelID($0) }
    }
}

enum MiniMaxVideoRetrieval: Sendable, Equatable {
    case processing(progress: Double?, etaSeconds: Double?)
    case completed(fileID: String?, downloadURL: URL?)
}

actor MiniMaxMediaClient {
    private static let minTimeoutSeconds: TimeInterval = 300

    private let provider: RemoteProvider
    private let session: URLSession

    init(provider: RemoteProvider, session: URLSession? = nil) throws {
        guard RemoteProviderService.isMiniMaxProvider(provider) else {
            throw MediaGenerationError.providerUnavailable
        }
        self.provider = provider
        self.session = session ?? GlobalProxySettings.sharedSession()
    }

    /// Resolve the effective MiniMax image model ID, mapping to the Highspeed/Turbo
    /// tier when `request.turbo == true`.
    static func effectiveImageModel(for request: MediaImageGenerationRequest) -> String {
        let model = request.target.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard request.turbo == true else { return model }
        switch model.lowercased() {
        case "minimax-h3-image":
            return "MiniMax-H3-Image-Highspeed"
        default:
            return model
        }
    }

    /// Resolve the effective MiniMax video model ID, mapping to the Max-Turbo / Fast
    /// tier when `request.turbo == true`.
    static func effectiveVideoModel(for request: MediaVideoGenerationRequest) -> String {
        let model = request.target.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard request.turbo == true else { return model }
        switch model.lowercased() {
        case "minimax-h3":
            return "MiniMax-H3-Max-Turbo"
        case "minimax-hailuo-2.3":
            return "MiniMax-Hailuo-2.3-Fast"
        default:
            return model
        }
    }

    // MARK: - Image Generation & Editing

    static func buildImagePayload(for request: MediaImageGenerationRequest) throws -> (path: String, body: [String: Any]) {
        let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw MediaGenerationError.invalidRequest("A prompt is required.")
        }
        let model = effectiveImageModel(for: request)
        var body: [String: Any] = [
            "model": model,
            "prompt": prompt,
            "n": max(1, min(10, request.count)),
            "response_format": "b64_json",
            "output_format": request.format.rawValue,
        ]
        if let width = request.width, let height = request.height, width > 0, height > 0 {
            // MiniMax API forbids combining explicit `size` with `aspect_ratio`/`area`.
            body["size"] = "\(width)x\(height)"
        } else {
            if let ratio = request.aspectRatio?.trimmingCharacters(in: .whitespacesAndNewlines),
                !ratio.isEmpty, ratio.lowercased() != "auto"
            {
                body["aspect_ratio"] = ratio
            }
            if let res = request.resolution?.trimmingCharacters(in: .whitespacesAndNewlines),
                !res.isEmpty, res.lowercased() != "auto"
            {
                body["area"] = res.uppercased()
            }
        }
        if let seed = request.seed {
            body["seed"] = seed
        }
        if let optimizer = request.promptOptimizer {
            body["prompt_optimizer"] = optimizer
        }
        if let watermark = request.aigcWatermark {
            body["aigc_watermark"] = watermark
        }
        let isEdit = !request.sourceImages.isEmpty
        if isEdit {
            let dataURIs = request.sourceImages.prefix(9).map { source in
                "data:\(source.mimeType);base64,\(source.data.base64EncodedString())"
            }
            body["images"] = dataURIs
            if let first = dataURIs.first {
                body["image"] = first
            }
            if let strength = request.strength {
                body["strength"] = strength
            }
        }
        return (isEdit ? "/images/edits" : "/images/generations", body)
    }

    func generateImage(_ request: MediaImageGenerationRequest) async throws -> [GeneratedMedia] {
        let (path, body) = try Self.buildImagePayload(for: request)
        let (data, http) = try await sendJSON(method: "POST", path: path, body: body)
        guard (200 ..< 300).contains(http.statusCode) else {
            throw Self.mapError(status: http.statusCode, data: data)
        }
        return try await decodeImageResponse(data, modelID: Self.effectiveImageModel(for: request), format: request.format)
    }

    private func decodeImageResponse(
        _ data: Data,
        modelID: String,
        format: ImageOutputFormat
    ) async throws -> [GeneratedMedia] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaGenerationError.invalidResponse
        }
        if let baseResp = root["base_resp"] as? [String: Any],
            let code = baseResp["status_code"] as? Int, code != 0
        {
            let msg = (baseResp["status_msg"] as? String) ?? "MiniMax returned status_code \(code)."
            throw MediaGenerationError.server(status: 400, message: msg)
        }

        // Handle both OpenAI-style `data: [{b64_json | url}]` and MiniMax `data: {image_base64: [...], image_urls: [...]}`.
        var payloads: [(bytes: Data?, url: URL?)] = []
        if let items = root["data"] as? [[String: Any]] {
            for item in items {
                if let b64 = item["b64_json"] as? String, let decoded = Data(base64Encoded: b64) {
                    payloads.append((decoded, nil))
                } else if let urlStr = item["url"] as? String, let url = URL(string: urlStr) {
                    payloads.append((nil, url))
                }
            }
        } else if let dataObj = root["data"] as? [String: Any] {
            if let b64s = dataObj["image_base64"] as? [String] {
                for b64 in b64s {
                    if let decoded = Data(base64Encoded: b64) {
                        payloads.append((decoded, nil))
                    }
                }
            }
            if payloads.isEmpty, let urls = dataObj["image_urls"] as? [String] {
                for urlStr in urls {
                    if let url = URL(string: urlStr) {
                        payloads.append((nil, url))
                    }
                }
            }
        }
        guard !payloads.isEmpty else {
            throw MediaGenerationError.invalidResponse
        }

        let directory = OsaurusPaths.generatedImages()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let reqID = UUID().uuidString.lowercased()
        var results: [GeneratedMedia] = []
        for (idx, item) in payloads.enumerated() {
            let bytes: Data
            if let raw = item.bytes {
                bytes = raw
            } else if let url = item.url {
                let (downloaded, resp) = try await session.data(from: url)
                guard let http = resp as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                    throw MediaGenerationError.invalidResponse
                }
                bytes = downloaded
            } else {
                continue
            }
            let detected = (try? MediaFileValidation.detectImageFormat(bytes)) ?? format
            let fileURL = directory.appendingPathComponent("minimax-\(reqID)-\(idx + 1).\(detected.rawValue)")
            try bytes.write(to: fileURL, options: .atomic)
            results.append(
                GeneratedMedia(
                    url: fileURL,
                    mimeType: "image/\(detected.rawValue)",
                    modelID: modelID,
                    kind: .image
                )
            )
        }
        guard !results.isEmpty else { throw MediaGenerationError.invalidResponse }
        return results
    }

    // MARK: - Video Generation (MiniMax H3 / H3 Max Turbo / Hailuo 2.3)

    static func parseDurationSeconds(_ raw: String) -> Int? {
        let digits = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "s", with: "", options: .caseInsensitive)
        return Int(digits)
    }

    static func buildVideoPayload(for request: MediaVideoGenerationRequest) throws -> [String: Any] {
        let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw MediaGenerationError.invalidRequest("A prompt is required for video generation.")
        }
        let model = effectiveVideoModel(for: request)
        var body: [String: Any] = [
            "model": model,
            "prompt": prompt,
        ]
        if let seconds = parseDurationSeconds(request.duration), seconds > 0 {
            body["duration"] = seconds
        }
        if let resolution = request.resolution?.trimmingCharacters(in: .whitespacesAndNewlines),
            !resolution.isEmpty, resolution.lowercased() != "auto"
        {
            body["resolution"] = resolution.uppercased()
        }
        if let ratio = request.aspectRatio?.trimmingCharacters(in: .whitespacesAndNewlines),
            !ratio.isEmpty, ratio.lowercased() != "auto"
        {
            body["aspect_ratio"] = ratio
        }
        if let audio = request.audio {
            body["generate_audio"] = audio
        }
        if let optimizer = request.promptOptimizer {
            body["prompt_optimizer"] = optimizer
        }
        if let watermark = request.aigcWatermark {
            body["aigc_watermark"] = watermark
        }

        let hasOmniReferences =
            !request.referenceImages.isEmpty
            || !request.referenceVideoURLs.isEmpty
            || !request.referenceAudioURLs.isEmpty

        if hasOmniReferences {
            // MiniMax-H3 omni-modal references (mutually exclusive with first/last keyframes).
            if !request.referenceImages.isEmpty {
                body["reference_image_urls"] = request.referenceImages.prefix(9).map { ref in
                    "data:\(ref.mimeType);base64,\(ref.data.base64EncodedString())"
                }
            }
            if !request.referenceVideoURLs.isEmpty {
                body["reference_video_urls"] = Array(request.referenceVideoURLs.prefix(3))
            }
            if !request.referenceAudioURLs.isEmpty {
                body["reference_audio_urls"] = Array(request.referenceAudioURLs.prefix(3))
            }
        } else {
            if let source = request.sourceImage {
                let mime = request.sourceImageMIMEType ?? "image/png"
                body["first_frame_image"] = "data:\(mime);base64,\(source.base64EncodedString())"
            }
            if let last = request.lastFrameImage {
                let mime = request.lastFrameImageMIMEType ?? "image/png"
                body["last_frame_image"] = "data:\(mime);base64,\(last.base64EncodedString())"
            }
        }
        return body
    }

    func quoteVideo(_ request: MediaVideoGenerationRequest) async throws -> MediaVideoQuote {
        _ = try Self.buildVideoPayload(for: request)
        // MiniMax bills directly per completed task without a separate pre-quote endpoint.
        return MediaVideoQuote(usd: 0)
    }

    func queueVideo(_ request: MediaVideoGenerationRequest) async throws -> (taskID: String, model: String) {
        let payload = try Self.buildVideoPayload(for: request)
        let (data, http) = try await sendJSON(method: "POST", path: "/video_generation", body: payload)
        guard (200 ..< 300).contains(http.statusCode) else {
            throw Self.mapError(status: http.statusCode, data: data)
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaGenerationError.invalidResponse
        }
        if let baseResp = root["base_resp"] as? [String: Any],
            let code = baseResp["status_code"] as? Int, code != 0
        {
            let msg = (baseResp["status_msg"] as? String) ?? "MiniMax video submission failed (\(code))."
            throw MediaGenerationError.server(status: 400, message: msg)
        }
        guard let taskID = (root["task_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !taskID.isEmpty
        else {
            throw MediaGenerationError.invalidResponse
        }
        return (taskID, Self.effectiveVideoModel(for: request))
    }

    func queryVideo(taskID: String) async throws -> MiniMaxVideoRetrieval {
        let encoded = taskID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? taskID
        let (data, http) = try await sendJSON(method: "GET", path: "/query/video_generation?task_id=\(encoded)", body: nil)
        guard (200 ..< 300).contains(http.statusCode) else {
            throw Self.mapError(status: http.statusCode, data: data)
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaGenerationError.invalidResponse
        }
        let status = (root["status"] as? String ?? "").lowercased()
        switch status {
        case "success", "succeeded", "completed":
            let fileID = (root["file_id"] as? String)
                ?? (root["file_id"] as? NSNumber)?.stringValue
            let directURL = ((root["content"] as? [String: Any])?["url"] as? String).flatMap(URL.init(string:))
                ?? (root["download_url"] as? String).flatMap(URL.init(string:))
            return .completed(fileID: fileID, downloadURL: directURL)
        case "fail", "failed", "error", "cancelled":
            let msg = ((root["base_resp"] as? [String: Any])?["status_msg"] as? String)
                ?? "MiniMax video generation failed."
            throw MediaGenerationError.server(status: 500, message: msg)
        default:
            return .processing(progress: nil, etaSeconds: nil)
        }
    }

    func resolveDownloadURL(fileID: String) async throws -> URL {
        let encoded = fileID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? fileID
        let (data, http) = try await sendJSON(method: "GET", path: "/files/retrieve?file_id=\(encoded)", body: nil)
        guard (200 ..< 300).contains(http.statusCode) else {
            throw Self.mapError(status: http.statusCode, data: data)
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let file = root["file"] as? [String: Any],
            let urlStr = file["download_url"] as? String,
            let url = URL(string: urlStr)
        else {
            throw MediaGenerationError.invalidResponse
        }
        return url
    }

    func downloadAndPersistVideo(from url: URL, taskID: String, modelID: String, kind: MediaGenerationKind) async throws -> GeneratedMedia {
        let (bytes, resp) = try await session.data(from: url)
        guard let http = resp as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode), !bytes.isEmpty else {
            throw MediaGenerationError.invalidResponse
        }
        let directory = OsaurusPaths.generatedVideos()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeID = taskID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let fileURL = directory.appendingPathComponent("minimax-\(safeID.isEmpty ? UUID().uuidString.lowercased() : safeID).mp4")
        try bytes.write(to: fileURL, options: .atomic)
        return GeneratedMedia(url: fileURL, mimeType: "video/mp4", modelID: modelID, kind: kind)
    }

    // MARK: - Transport

    private func sendJSON(method: String, path: String, body: [String: Any]?) async throws -> (Data, HTTPURLResponse) {
        guard let url = provider.url(for: path) else {
            throw MediaGenerationError.providerUnavailable
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = max(provider.timeout, Self.minTimeoutSeconds)
        let headers = await provider.resolvedHeadersOffMainActor()
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw MediaGenerationError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw MediaGenerationError.invalidResponse
        }
        return (data, http)
    }

    private static func mapError(status: Int, data: Data) -> MediaGenerationError {
        if status == 401 || status == 403 { return .authenticationRequired }
        if status == 402 { return .insufficientFunds }
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let baseResp = root["base_resp"] as? [String: Any], let msg = baseResp["status_msg"] as? String {
                return .server(status: status, message: msg)
            }
            if let err = root["error"] as? [String: Any], let msg = err["message"] as? String {
                return .server(status: status, message: msg)
            }
        }
        return .server(status: status, message: "MiniMax API error (HTTP \(status)).")
    }
}
