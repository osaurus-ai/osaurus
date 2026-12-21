import Foundation

/// Resolves local video values before residency changes or weight loading.
/// No frame, size or sampler setting is silently clamped.
struct LocalVideoRequestPolicy: Sendable {
    /// Capability descriptor for a local video model family (e.g. MiniMax-H3,
    /// Wan 2.1/2.2, LTX-2, HunyuanVideo, CogVideoX on TREX).
    struct VideoCapabilities: Sendable, Equatable {
        let family: String
        let defaultWidth: Int
        let defaultHeight: Int
        let defaultFrames: Int
        let defaultFPS: Int
        let defaultSteps: Int
        let defaultGuidance: Float
        let supportsAudio: Bool
        let supportsTextToVideo: Bool
        let supportsImageToVideo: Bool
        let supportsTurbo: Bool
        let supportsRefImages: Bool
        let maxRefImages: Int
        let supportsFlf2v: Bool
    }

    let width: Int
    let height: Int
    let frames: Int
    let fps: Int
    let steps: Int
    let guidance: Float

    static let defaultFPS = 16

    init(_ request: MediaVideoGenerationRequest) throws {
        #if canImport(TrexLM)
            if LocalRuntimeBackendStore.shared.resolvedEngine(
                for: .imageVideo,
                modelId: request.target.modelID,
                modelName: request.target.modelID
            ) == .trex,
                LocalRuntimeBackends.trexImageVideo != nil,
                let dir = TrexImageVideoBackend.resolveModelDirectory(
                    for: request.target.modelID,
                    in: ImageGenerationService.imageModelsRoot()
                ),
                let inspected = try? TrexImageVideoBackend.inspectDirectory(dir),
                inspected.kind == "videoGen"
            {
                try self.init(request, capabilities: inspected.videoPolicyCapabilities)
                return
            }
        #endif
        try self.init(wan21: request)
    }

    private init(wan21 request: MediaVideoGenerationRequest) throws {
        guard request.audio != true else {
            throw MediaGenerationError.invalidRequest("Wan 2.1 does not generate audio.")
        }
        switch (request.resolution ?? "480p", request.aspectRatio ?? "16:9") {
        case ("480p", "16:9"): width = request.width ?? 832; height = request.height ?? 480
        case ("480p", "9:16"): width = request.width ?? 480; height = request.height ?? 832
        case ("480p", "1:1"): width = request.width ?? 480; height = request.height ?? 480
        case ("720p", "16:9"): width = request.width ?? 1280; height = request.height ?? 720
        case ("720p", "9:16"): width = request.width ?? 720; height = request.height ?? 1280
        case ("720p", "1:1"): width = request.width ?? 720; height = request.height ?? 720
        default: throw MediaGenerationError.invalidRequest("Unsupported local video resolution or aspect ratio.")
        }
        fps = request.fps ?? Self.defaultFPS
        steps = request.steps ?? 50
        guidance = request.guidance ?? 5
        let durationText = request.duration.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = durationText.hasSuffix("s") ? String(durationText.dropLast()) : durationText
        guard let seconds = Double(number), seconds.isFinite, seconds > 0,
            (1...240).contains(fps), seconds * Double(fps) < Double(Int32.max) else {
            throw MediaGenerationError.invalidRequest("Video duration and fps must be positive and finite.")
        }
        let exactFrames = seconds * Double(fps)
        frames = request.frameCount ?? Int(exactFrames.rounded())
        guard frames > 0, frames % 4 == 1, abs(Double(frames) - exactFrames) < 0.0001 else {
            throw MediaGenerationError.invalidRequest("Wan requires 4n+1 frames and duration = frames/fps; 49 frames at 16 fps is 3.0625s.")
        }
        let pixels = width.multipliedReportingOverflow(by: height)
        guard width >= 16, height >= 16, width % 16 == 0, height % 16 == 0,
            !pixels.overflow, pixels.partialValue <= Int(Int32.max) / frames,
            steps > 0, guidance.isFinite, guidance >= 0 else {
            throw MediaGenerationError.invalidRequest("Wan requires positive multiples of 16, valid tensor dimensions, positive steps and finite guidance.")
        }
    }

    init(_ request: MediaVideoGenerationRequest, capabilities: VideoCapabilities) throws {
        if request.audio == true && !capabilities.supportsAudio {
            throw MediaGenerationError.invalidRequest(
                "\(capabilities.family) does not support joint audio generation."
            )
        }
        if request.turbo == true && !capabilities.supportsTurbo {
            throw MediaGenerationError.invalidRequest(
                "\(capabilities.family) does not support turbo mode."
            )
        }
        if request.sourceImage != nil && !capabilities.supportsImageToVideo {
            throw MediaGenerationError.invalidRequest(
                "\(capabilities.family) does not support image-to-video generation."
            )
        }
        if request.sourceImage == nil && !capabilities.supportsTextToVideo {
            throw MediaGenerationError.invalidRequest(
                "\(capabilities.family) requires a source image for image-to-video generation."
            )
        }
        if !request.referenceImages.isEmpty {
            guard capabilities.supportsRefImages else {
                throw MediaGenerationError.invalidRequest(
                    "\(capabilities.family) does not support reference images."
                )
            }
            if capabilities.maxRefImages > 0 && request.referenceImages.count > capabilities.maxRefImages {
                throw MediaGenerationError.invalidRequest(
                    "\(capabilities.family) supports at most \(capabilities.maxRefImages) reference image(s)."
                )
            }
        }
        if request.lastFrameImage != nil && !capabilities.supportsFlf2v {
            throw MediaGenerationError.invalidRequest(
                "\(capabilities.family) does not support last-frame conditioning."
            )
        }
        if !request.referenceAudioURLs.isEmpty && !capabilities.supportsAudio {
            throw MediaGenerationError.invalidRequest(
                "\(capabilities.family) does not support reference audio."
            )
        }

        if let explicitW = request.width, let explicitH = request.height {
            width = explicitW
            height = explicitH
        } else if request.resolution == nil && request.aspectRatio == nil {
            width = request.width ?? max(16, capabilities.defaultWidth)
            height = request.height ?? max(16, capabilities.defaultHeight)
        } else {
            let resolved = try Self.resolveDimensions(
                resolution: request.resolution ?? "480p",
                aspectRatio: request.aspectRatio ?? "16:9"
            )
            width = request.width ?? resolved.width
            height = request.height ?? resolved.height
        }

        fps = request.fps ?? max(1, capabilities.defaultFPS)
        steps = request.steps ?? max(1, capabilities.defaultSteps)
        guidance = request.guidance ?? capabilities.defaultGuidance

        let durationText = request.duration.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = durationText.hasSuffix("s") ? String(durationText.dropLast()) : durationText
        guard let seconds = Double(number), seconds.isFinite, seconds > 0,
            (1...240).contains(fps), seconds * Double(fps) < Double(Int32.max) else {
            throw MediaGenerationError.invalidRequest("Video duration and fps must be positive and finite.")
        }
        let exactFrames = seconds * Double(fps)
        frames = request.frameCount ?? Int(exactFrames.rounded())

        let familyLower = capabilities.family.lowercased()
        if familyLower == "wan" {
            guard frames > 0, frames % 4 == 1 else {
                throw MediaGenerationError.invalidRequest(
                    "Wan requires 4n+1 frames (e.g. 49 frames at 16 fps is 3.0625s)."
                )
            }
            if request.frameCount == nil {
                guard abs(Double(frames) - exactFrames) < 0.01 else {
                    throw MediaGenerationError.invalidRequest(
                        "Wan requires 4n+1 frames and duration = frames/fps; 49 frames at 16 fps is 3.0625s."
                    )
                }
            }
        } else if familyLower.contains("ltx") {
            guard frames > 0 else {
                throw MediaGenerationError.invalidRequest("Video frame count must be positive.")
            }
            if let explicit = request.frameCount, explicit % 8 != 1 {
                throw MediaGenerationError.invalidRequest(
                    "LTX-2 requires 8n+1 frames (e.g. 97 or 121 frames)."
                )
            }
        } else {
            guard frames > 0 else {
                throw MediaGenerationError.invalidRequest("Video frame count must be positive.")
            }
        }

        let pixels = width.multipliedReportingOverflow(by: height)
        guard width >= 16, height >= 16, width % 16 == 0, height % 16 == 0,
            !pixels.overflow, pixels.partialValue <= Int(Int32.max) / frames,
            steps > 0, guidance.isFinite, guidance >= 0 else {
            throw MediaGenerationError.invalidRequest(
                "\(capabilities.family) requires positive multiples of 16, valid tensor dimensions, positive steps and finite guidance."
            )
        }
    }

    private static func resolveDimensions(
        resolution: String,
        aspectRatio: String
    ) throws -> (width: Int, height: Int) {
        switch (resolution.lowercased(), aspectRatio) {
        case ("480p", "16:9"): return (832, 480)
        case ("480p", "9:16"): return (480, 832)
        case ("480p", "1:1"): return (480, 480)
        case ("480p", "4:3"): return (640, 480)
        case ("480p", "3:4"): return (480, 640)
        case ("540p", "16:9"): return (960, 544)
        case ("540p", "9:16"): return (544, 960)
        case ("540p", "1:1"): return (544, 544)
        case ("720p", "16:9"): return (1280, 720)
        case ("720p", "9:16"): return (720, 1280)
        case ("720p", "1:1"): return (720, 720)
        case ("720p", "4:3"): return (960, 720)
        case ("720p", "3:4"): return (720, 960)
        case ("768p", "16:9"): return (1360, 768)
        case ("768p", "9:16"): return (768, 1360)
        case ("768p", "1:1"): return (768, 768)
        case ("1080p", "16:9"): return (1920, 1088)
        case ("1080p", "9:16"): return (1088, 1920)
        case ("1080p", "1:1"): return (1088, 1088)
        default:
            throw MediaGenerationError.invalidRequest("Unsupported local video resolution or aspect ratio.")
        }
    }
}
