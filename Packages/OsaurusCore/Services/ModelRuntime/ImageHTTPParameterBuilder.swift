import Foundation
import ImageIO

/// Local HTTP job plus the request parameters resolved for its actual installed bundle.
/// Final activity logs merge these facts, so wide Q21 requests are not reported
/// as their former 1024-clamped dimensions. No deferred/shared snapshot state.
struct ImageHTTPPreparedJob: Sendable {
    let stream: AsyncThrowingStream<ImageGenerationEvent, Error>
    var width: Int? = nil
    var height: Int? = nil
    var sourceCount: Int? = nil

    var activityDetails: [String: String] {
        var result: [String: String] = [:]
        if let width, let height { result["size"] = "\(width)x\(height)" }
        if let sourceCount { result["source_images"] = String(sourceCount) }
        return result
    }

    static func failure(_ message: String) -> Self {
        Self(stream: AsyncThrowingStream { continuation in
            continuation.yield(.failed(message: message, hfAuth: false))
            continuation.finish()
        })
    }
}

/// The existing endpoint envelope is retained for older image families.
/// Q21 consumes explicit supported values without rounding or step clamping.
/// Classification is exclusively the resolved ImageModelInfo canonical field.
enum ImageHTTPParameterBuilder {
    /// Provider adapters currently accept one base seed, not native seed arrays
    /// or GPU batch sizing. Reject these before any billable remote request.
    static func validateRemoteBatch(_ request: ImageGenerationRequestDTO) throws {
        guard request.seeds == nil, request.batch_size == nil,
            request.sampler == nil, request.scheduler == nil, request.shift == nil,
            request.preview_interval == nil, request.preview_max_pixel == nil, request.adapters == nil else {
            throw ImageGenerationError.invalidRequest("seeds, batch_size, sampler, scheduler, shift, adapters and previews require a local image model")
        }
    }

    static func limits(for info: ImageModelInfo) -> ImageLimitsDTO {
        limits(canonicalName: info.canonicalName, capabilities: info.capabilities, runtime: info.requestLimits)
    }

    /// The same limits from a picker item's fields, for `/models/picker`.
    static func limits(canonicalName: String?, capabilities: ImageModelCapabilities,
                       runtime: ImageRequestLimits? = nil) -> ImageLimitsDTO {
        if let runtime {
            return ImageLimitsDTO(min_steps: runtime.minimumSteps, max_steps: runtime.maximumSteps,
                size_multiple: runtime.dimensionMultiple, max_pixels: runtime.maximumPixels,
                supported_sizes: [], min_dimension: runtime.minimumDimension,
                max_dimension: runtime.maximumDimension, fixed_steps: runtime.fixedSteps,
                max_images: runtime.maximumImages, max_source_images: runtime.maximumSourceImages,
                formats: runtime.formats, samplers: runtime.samplers, schedulers: runtime.schedulers)
        }
        if canonicalName == "flux3-image-klein" {
            return ImageLimitsDTO(min_steps: 1, max_steps: nil, size_multiple: 16, max_pixels: nil,
                supported_sizes: [], min_dimension: 64, max_dimension: 4096,
                max_source_images: 10, formats: ["png"], samplers: ["euler"], schedulers: ["flow-map"])
        }
        if canonicalName == "ideogram-4.6" {
            return ImageLimitsDTO(min_steps: 1, max_steps: nil, size_multiple: 16, max_pixels: nil,
                supported_sizes: [], min_dimension: 64, max_dimension: 4096,
                max_source_images: 10, formats: ["png"], samplers: ["euler"], schedulers: ["ideogram-logit-normal"])
        }
        let q21 = ImageModelRequestPolicy.isQwen21Family(canonicalName)
        let q21Max = ImageModelRequestPolicy.q21MaximumDimension
        return ImageLimitsDTO(min_steps: q21 ? 2 : 1, max_steps: 50,
            size_multiple: capabilities.dimensionMultiple,
            max_pixels: q21 ? q21Max * q21Max : 1024 * 1024,
            supported_sizes: q21
                ? ImageModelRequestPolicy.qwen21SupportedSizeStrings
                : ["512x512", "768x768", "1024x1024"],
            min_dimension: q21 ? 32 : nil,
            max_dimension: q21 ? q21Max : nil)
    }

    static func generation(_ request: ImageGenerationRequestDTO, info: ImageModelInfo) throws
        -> ImageGenerationParameters
    {
        let policy = ImageModelRequestPolicy(canonical: info.canonicalName)
        let q21 = policy.isQwen21
        let (width, height) = try dimensions(size: request.size, width: request.width,
            height: request.height, isQwen21: q21)
        return ImageGenerationParameters(model: info.id, prompt: request.prompt,
            negativePrompt: request.negative_prompt, width: width, height: height,
            steps: request.steps,
            guidance: request.guidance.map(Float.init), seed: request.seed,
            numImages: request.n ?? 1, seeds: request.seeds, batchSize: request.batch_size ?? 1, outputFormat: try outputFormat(request.output_format, isQwen21: policy.isDual),
            sampler: request.sampler, scheduler: request.scheduler, shift: request.shift,
            previewInterval: request.preview_interval, previewMaxPixel: request.preview_max_pixel ?? 256, adapters: request.adapters ?? [],
            turbo: request.turbo)
    }

    static func edit(_ request: ImageEditRequestDTO, info: ImageModelInfo, decodedSources: [Data?]) throws
        -> ImageEditParameters
    {
        let policy = ImageModelRequestPolicy(canonical: info.canonicalName)
        let q21 = policy.isQwen21
        let rawCount = (request.images ?? [request.image].compactMap { $0 }).count
        let sources: [Data]
        if policy.isDual {
            guard decodedSources.count == rawCount,
                rawCount > 0, decodedSources.allSatisfy({ $0 != nil })
            else { throw ImageGenerationError.invalidRequest("edit requires valid ordered source images") }
            sources = decodedSources.compactMap { $0 }
            try validateSourceImages(sources, maximumBytes: policy.isCFGFreeDual ? nil : 80 * 1024 * 1024)
        } else {
            guard decodedSources.count == rawCount, rawCount > 0, decodedSources.allSatisfy({ $0 != nil }) else {
                throw ImageGenerationError.invalidRequest("edit requires valid ordered source images")
            }
            sources = decodedSources.compactMap { $0 }
            try validateSourceImages(sources, maximumBytes: 80 * 1024 * 1024)
        }
        var maskData: Data?
        if let rawMask = request.mask {
            guard let decodedMask = HTTPHandler.decodeImageInput(rawMask), !decodedMask.isEmpty else {
                throw ImageGenerationError.invalidRequest("mask image must be valid base64 or a data URI")
            }
            guard info.capabilities.mask else {
                throw ImageGenerationError.engine("mask editing is not implemented for this model")
            }
            try validateSourceImages([decodedMask], maximumBytes: policy.isCFGFreeDual ? nil : 80 * 1024 * 1024)
            maskData = decodedMask
        }
        let (width, height) = try dimensions(size: request.size, width: request.width,
            height: request.height, isQwen21: q21)
        return ImageEditParameters(model: info.id, prompt: request.prompt, sourceImages: sources,
            maskImage: maskData,
            negativePrompt: request.negative_prompt, strength: request.strength.map(Float.init),
            width: width, height: height,
            steps: request.steps,
            guidance: request.guidance.map(Float.init), seed: request.seed,
            outputFormat: try outputFormat(request.output_format, isQwen21: policy.isDual),
            sampler: request.sampler, scheduler: request.scheduler, shift: request.shift,
            previewInterval: request.preview_interval, previewMaxPixel: request.preview_max_pixel ?? 256, adapters: request.adapters ?? [],
            turbo: request.turbo)
    }

    static func dimensions(size: String?, width: Int?, height: Int?, isQwen21: Bool) throws -> (Int?, Int?) {
        var fromSize: (Int, Int)?
        if let size {
            let parts = size.lowercased().split(separator: "x", omittingEmptySubsequences: false)
            guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else {
                throw ImageGenerationError.invalidRequest("size must be a valid WIDTHxHEIGHT pair")
            }
            fromSize = (width, height)
        }
        // Explicit duplicate representations must agree. Neither a partial
        // dimension nor a size pair may silently disappear behind the other.
        if let fromSize {
            guard width == nil || width == fromSize.0, height == nil || height == fromSize.1 else {
                throw ImageGenerationError.invalidRequest("explicit dimensions conflict with size")
            }
            return (fromSize.0, fromSize.1)
        }
        return (width, height)
    }

    static func validateSourceImages(_ sources: [Data], maximumBytes: Int? = 80 * 1024 * 1024) throws {
        for (index, data) in sources.enumerated() {
            guard !data.isEmpty, maximumBytes.map({ data.count <= $0 }) ?? true,
                let source = CGImageSourceCreateWithData(data as CFData, nil),
                CGImageSourceCreateImageAtIndex(source, 0,
                    [kCGImageSourceShouldCache: false] as CFDictionary) != nil
            else {
                throw ImageGenerationError.invalidRequest(maximumBytes == nil ? "source image \(index + 1) is invalid" : "source image \(index + 1) is invalid or exceeds 80 MB")
            }
        }
    }

    /// Strict output format parser matching `/images/upscale`: accepts `nil`,
    /// `"png"`, `"jpeg"`, `"jpg"`, or `"webp"` and rejects any unknown format.
    static func parseOutputFormat(_ raw: String?) throws -> ImageOutputFormat {
        guard let raw else { return .png }
        switch raw.lowercased() {
        case "png": return .png
        case "jpeg", "jpg": return .jpeg
        case "webp": return .webp
        default:
            throw ImageGenerationError.invalidRequest(
                "Invalid output_format: use png, jpeg, jpg or webp as supported by the model"
            )
        }
    }

    private static func outputFormat(_ raw: String?, isQwen21: Bool) throws -> ImageOutputFormat {
        let parsed = try parseOutputFormat(raw)
        if isQwen21, parsed != .png {
            throw ImageGenerationError.invalidRequest("This image model supports PNG output only")
        }
        return parsed
    }
}
