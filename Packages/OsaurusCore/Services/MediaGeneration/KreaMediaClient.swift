//
//  KreaMediaClient.swift
//  osaurus
//
//  Remote media client for Krea API (`api.krea.ai`): Krea 2 / Krea 2 Turbo image
//  generation, image editing, and video generation with full Krea parameter support.
//

import Foundation

enum KreaMediaCatalog {
    static let aspectRatios = ["1:1", "4:3", "3:2", "16:9", "2.35:1", "4:5", "3:4", "2:3", "9:16"]

    static func mediaModels(for provider: RemoteProvider) -> [MediaModelInfo] {
        guard RemoteProviderService.isKreaProvider(provider) else { return [] }
        let imageSpecs: [(id: String, name: String)] = [
            ("krea-2/medium-turbo", "Krea 2 Turbo"),
            ("krea-2", "Krea 2"),
        ]
        var models: [MediaModelInfo] = imageSpecs.map { spec in
            MediaModelInfo(
                target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: spec.id),
                displayName: spec.name,
                providerName: provider.name,
                kind: .image,
                constraints: MediaModelConstraints(
                    aspectRatios: aspectRatios,
                    defaultAspectRatio: "1:1",
                    resolutions: ["1K", "2K", "4K"],
                    defaultResolution: "1K",
                    supportsImageEdit: true,
                    supportsUpscale: false,
                    supportsNegativePrompt: false,
                    maxSourceImages: 4,
                    supportsTurbo: true
                ),
                pricing: nil,
                privacy: nil,
                offline: false,
                deprecatedAt: nil
            )
        }
        for (id, name) in [("krea-video-turbo", "Krea Video Turbo"), ("krea-video", "Krea Video")] {
            for kind in [MediaGenerationKind.textToVideo, MediaGenerationKind.imageToVideo] {
                models.append(
                    MediaModelInfo(
                        target: MediaModelTarget(backend: .remoteProvider(provider.id), modelID: id),
                        displayName: name,
                        providerName: provider.name,
                        kind: kind,
                        constraints: MediaModelConstraints(
                            aspectRatios: ["16:9", "9:16", "1:1"],
                            defaultAspectRatio: "16:9",
                            resolutions: ["720p", "1080p"],
                            defaultResolution: "720p",
                            durations: ["5", "10"],
                            supportsAudio: false,
                            audioConfigurable: false,
                            supportsImageEdit: false,
                            supportsUpscale: false,
                            supportsNegativePrompt: false,
                            maxSourceImages: 2,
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
}

enum KreaVideoRetrieval: Sendable, Equatable {
    case processing(progress: Double?)
    case completed(URL)
}

actor KreaMediaClient {
    private static let minTimeoutSeconds: TimeInterval = 300

    private let provider: RemoteProvider
    private let session: URLSession

    init(provider: RemoteProvider, session: URLSession? = nil) throws {
        guard RemoteProviderService.isKreaProvider(provider) else {
            throw MediaGenerationError.providerUnavailable
        }
        self.provider = provider
        self.session = session ?? GlobalProxySettings.sharedSession()
    }

    static func effectiveImageModel(for request: MediaImageGenerationRequest) -> String {
        let model = request.target.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard request.turbo == true else { return model }
        if model.lowercased() == "krea-2" {
            return "krea-2/medium-turbo"
        }
        return model
    }

    static func effectiveVideoModel(for request: MediaVideoGenerationRequest) -> String {
        let model = request.target.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard request.turbo == true else { return model }
        if model.lowercased() == "krea-video" {
            return "krea-video-turbo"
        }
        return model
    }

    static func buildImagePayload(for request: MediaImageGenerationRequest) throws -> (path: String, body: [String: Any]) {
        let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw MediaGenerationError.invalidRequest("A prompt is required.")
        }
        let model = effectiveImageModel(for: request)
        var body: [String: Any] = [
            "prompt": prompt,
            "aspect_ratio": (request.aspectRatio?.isEmpty == false ? request.aspectRatio! : "1:1"),
            "resolution": (request.resolution?.isEmpty == false ? request.resolution!.uppercased() : "1K"),
        ]
        if let creativity = request.creativity?.trimmingCharacters(in: .whitespacesAndNewlines), !creativity.isEmpty {
            body["creativity"] = creativity
        }
        if let seed = request.seed {
            body["seed"] = seed
        }
        if let intensity = request.intensity {
            body["intensity"] = max(-100, min(100, intensity))
        }
        if let complexity = request.complexity {
            body["complexity"] = max(-100, min(100, complexity))
        }
        if let movement = request.movement {
            body["movement"] = max(-100, min(100, movement))
        }
        if !request.styleReferences.isEmpty {
            body["image_style_references"] = request.styleReferences.map { ["url": $0, "strength": 0.5] }
        }
        if !request.sourceImages.isEmpty {
            let dataURIs = request.sourceImages.prefix(4).map {
                "data:\($0.mimeType);base64,\($0.data.base64EncodedString())"
            }
            body["image_url"] = dataURIs[0]
            if dataURIs.count > 1 {
                body["images"] = dataURIs
            }
            if let strength = request.strength {
                body["strength"] = strength
            }
            body["model"] = model
            return ("/images/edit", body)
        }
        let path = model.lowercased().contains("turbo")
            ? "/generate/image/krea/krea-2/medium-turbo"
            : "/generate/image/krea/\(model)"
        return (path, body)
    }

    func generateImage(_ request: MediaImageGenerationRequest) async throws -> [GeneratedMedia] {
        let (path, body) = try Self.buildImagePayload(for: request)
        let count = max(1, request.count)
        let effectiveModel = Self.effectiveImageModel(for: request)
        var results: [GeneratedMedia] = []
        let directory = OsaurusPaths.generatedImages()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        for idx in 0 ..< count {
            try Task.checkCancellation()
            let (data, http) = try await sendJSON(method: "POST", path: path, body: body)
            guard (200 ..< 300).contains(http.statusCode) else {
                throw Self.mapError(status: http.statusCode, data: data)
            }
            let imageURLs = try await resolveImageURLs(from: data)
            for (subIdx, url) in imageURLs.enumerated() {
                let (bytes, dlResp) = try await session.data(from: url)
                guard let dlHTTP = dlResp as? HTTPURLResponse, (200 ..< 300).contains(dlHTTP.statusCode) else {
                    throw MediaGenerationError.invalidResponse
                }
                let detected = (try? MediaFileValidation.detectImageFormat(bytes)) ?? request.format
                let outURL = directory.appendingPathComponent(
                    "krea-\(UUID().uuidString.lowercased())-\(idx + 1)-\(subIdx + 1).\(detected.rawValue)")
                try bytes.write(to: outURL, options: .atomic)
                results.append(
                    GeneratedMedia(url: outURL, mimeType: "image/\(detected.rawValue)", modelID: effectiveModel, kind: .image)
                )
            }
        }
        guard !results.isEmpty else { throw MediaGenerationError.invalidResponse }
        return results
    }

    private func resolveImageURLs(from data: Data) async throws -> [URL] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaGenerationError.invalidResponse
        }
        if let direct = Self.extractURLs(from: root), !direct.isEmpty {
            return direct
        }
        guard let jobID = (root["job_id"] as? String) ?? (root["id"] as? String) else {
            throw MediaGenerationError.invalidResponse
        }
        let deadline = Date().addingTimeInterval(Self.minTimeoutSeconds)
        while Date() < deadline {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let (pollData, http) = try await sendJSON(method: "GET", path: "/jobs/\(jobID)", body: nil)
            guard (200 ..< 300).contains(http.statusCode),
                let poll = try? JSONSerialization.jsonObject(with: pollData) as? [String: Any]
            else { continue }
            let status = (poll["status"] as? String ?? "").lowercased()
            if status == "failed" || status == "error" || status == "cancelled" {
                throw MediaGenerationError.server(status: 500, message: (poll["error"] as? String) ?? "Krea job failed.")
            }
            if let urls = Self.extractURLs(from: poll), !urls.isEmpty {
                return urls
            }
        }
        throw MediaGenerationError.server(status: 504, message: "Krea image generation timed out.")
    }

    private static func extractURLs(from dict: [String: Any]) -> [URL]? {
        if let result = dict["result"] as? [String: Any], let urls = result["urls"] as? [String] {
            return urls.compactMap(URL.init(string:))
        }
        if let urls = dict["urls"] as? [String] {
            return urls.compactMap(URL.init(string:))
        }
        if let url = (dict["url"] as? String).flatMap(URL.init(string:)) {
            return [url]
        }
        return nil
    }

    // MARK: - Video

    static func buildVideoPayload(for request: MediaVideoGenerationRequest) throws -> [String: Any] {
        let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw MediaGenerationError.invalidRequest("A prompt is required for video generation.")
        }
        var body: [String: Any] = [
            "model": effectiveVideoModel(for: request),
            "prompt": prompt,
            "duration": MiniMaxMediaClient.parseDurationSeconds(request.duration) ?? 5,
        ]
        if let ratio = request.aspectRatio, !ratio.isEmpty { body["aspect_ratio"] = ratio }
        if let res = request.resolution, !res.isEmpty { body["resolution"] = res }
        if let turbo = request.turbo { body["turbo"] = turbo }
        if let source = request.sourceImage {
            let mime = request.sourceImageMIMEType ?? "image/png"
            body["first_frame_image"] = "data:\(mime);base64,\(source.base64EncodedString())"
        }
        if let last = request.lastFrameImage {
            let mime = request.lastFrameImageMIMEType ?? "image/png"
            body["last_frame_image"] = "data:\(mime);base64,\(last.base64EncodedString())"
        }
        return body
    }

    func quoteVideo(_ request: MediaVideoGenerationRequest) async throws -> MediaVideoQuote {
        _ = try Self.buildVideoPayload(for: request)
        return MediaVideoQuote(usd: 0)
    }

    func queueVideo(_ request: MediaVideoGenerationRequest) async throws -> (jobID: String, model: String) {
        let payload = try Self.buildVideoPayload(for: request)
        let (data, http) = try await sendJSON(method: "POST", path: "/videos/generate", body: payload)
        guard (200 ..< 300).contains(http.statusCode) else {
            throw Self.mapError(status: http.statusCode, data: data)
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let jobID = (root["job_id"] as? String) ?? (root["id"] as? String),
            !jobID.isEmpty
        else {
            throw MediaGenerationError.invalidResponse
        }
        return (jobID, Self.effectiveVideoModel(for: request))
    }

    func queryVideo(jobID: String) async throws -> KreaVideoRetrieval {
        let (data, http) = try await sendJSON(method: "GET", path: "/jobs/\(jobID)", body: nil)
        guard (200 ..< 300).contains(http.statusCode) else {
            throw Self.mapError(status: http.statusCode, data: data)
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaGenerationError.invalidResponse
        }
        let status = (root["status"] as? String ?? "").lowercased()
        if status == "failed" || status == "error" || status == "cancelled" {
            throw MediaGenerationError.server(status: 500, message: (root["error"] as? String) ?? "Krea video failed.")
        }
        if let url = Self.extractURLs(from: root)?.first {
            return .completed(url)
        }
        let progress = root["progress"] as? Double
        return .processing(progress: progress)
    }

    func downloadAndPersistVideo(from url: URL, jobID: String, modelID: String, kind: MediaGenerationKind) async throws -> GeneratedMedia {
        let (bytes, resp) = try await session.data(from: url)
        guard let http = resp as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode), !bytes.isEmpty else {
            throw MediaGenerationError.invalidResponse
        }
        let directory = OsaurusPaths.generatedVideos()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeID = jobID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let fileURL = directory.appendingPathComponent("krea-\(safeID.isEmpty ? UUID().uuidString.lowercased() : safeID).mp4")
        try bytes.write(to: fileURL, options: .atomic)
        return GeneratedMedia(url: fileURL, mimeType: "video/mp4", modelID: modelID, kind: kind)
    }

    private func sendJSON(method: String, path: String, body: [String: Any]?) async throws -> (Data, HTTPURLResponse) {
        guard let base = provider.baseURL ?? URL(string: "https://\(provider.host)") else {
            throw MediaGenerationError.providerUnavailable
        }
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard let url = URL(string: cleanPath, relativeTo: base) else {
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
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let msg = (root["detail"] as? String) ?? (root["message"] as? String) ?? ((root["error"] as? [String: Any])?["message"] as? String)
        {
            return .server(status: status, message: msg)
        }
        return .server(status: status, message: "Krea API error (HTTP \(status)).")
    }
}
