//
//  LocalImageVideoBackend.swift
//  osaurus
//
//  Engine-neutral protocol for local image & video inspection, generation,
//  editing, upscaling, and cancellation. Reuses Osaurus's engine-independent
//  media parameter and event types without importing `vMLXFlux` or `TrexLM`.
//

import Foundation

/// Zero-GPU-load inspection result for an on-device image or video bundle.
struct LocalMediaBundleInspection: Sendable, Equatable {
    var info: ImageModelInfo
    var engineFamily: String?
    var supportsTextToImage: Bool
    var supportsImageEdit: Bool
    var supportsUpscale: Bool
    var supportsTextToVideo: Bool
    var supportsImageToVideo: Bool
    var estimatedWeightBytes: UInt64

    init(
        info: ImageModelInfo,
        engineFamily: String? = nil,
        supportsTextToImage: Bool = false,
        supportsImageEdit: Bool = false,
        supportsUpscale: Bool = false,
        supportsTextToVideo: Bool = false,
        supportsImageToVideo: Bool = false,
        estimatedWeightBytes: UInt64 = 0
    ) {
        self.info = info
        self.engineFamily = engineFamily
        self.supportsTextToImage = supportsTextToImage
        self.supportsImageEdit = supportsImageEdit
        self.supportsUpscale = supportsUpscale
        self.supportsTextToVideo = supportsTextToVideo
        self.supportsImageToVideo = supportsImageToVideo
        self.estimatedWeightBytes = estimatedWeightBytes
    }
}

/// Engine seam for local image and video diffusion/upscaling models.
protocol LocalImageVideoBackend: Sendable {
    var engine: LocalInferenceEngine { get }

    /// Inspects an image or video bundle on disk without loading weights to GPU.
    func inspect(directory: URL) async throws -> LocalMediaBundleInspection

    /// Whether this backend can serve the given installed media model identifier.
    func serves(model: String) async -> Bool

    /// Text-to-image generation streaming step progress, previews, and outputs.
    func generate(
        _ params: ImageGenerationParameters,
        jobID: String?,
        interrupt: InterruptToken?
    ) -> AsyncThrowingStream<ImageGenerationEvent, Error>

    /// Single- or multi-reference image edit streaming step progress and outputs.
    func edit(
        _ params: ImageEditParameters,
        jobID: String?,
        interrupt: InterruptToken?
    ) -> AsyncThrowingStream<ImageGenerationEvent, Error>

    /// Super-resolution upscale streaming progress and outputs.
    func upscale(
        _ params: ImageUpscaleParameters,
        jobID: String?,
        interrupt: InterruptToken?
    ) -> AsyncThrowingStream<ImageGenerationEvent, Error>

    /// Text-to-video or image-to-video generation with structured progress and cancellation.
    func generateVideo(
        _ request: MediaVideoGenerationRequest,
        jobID: String?,
        interrupt: InterruptToken?,
        progress: @escaping @Sendable (MediaGenerationEvent) -> Void
    ) async throws -> GeneratedMedia

    /// Cancels an active image or video job by identifier.
    func cancel(jobID: String) async

    /// Unloads resident image/video weights and releases GPU buffers.
    func unload() async
}
