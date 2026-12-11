import Foundation

/// App admission/parameter contract. Engine numerics remain bundle-owned.
struct ImageModelRequestPolicy: Sendable {
    let canonical: String?
    /// Qwen-Image-2.1 family: the base model and its 8-step Turbo distill share the engine class,
    /// the dual text-to-image + reference-edit bundle and this request contract.
    var isQwen21: Bool { Self.isQwen21Family(canonical) }
    static func isQwen21Family(_ canonical: String?) -> Bool {
        canonical == "qwen-image-2.1" || canonical == "qwen-image-2.1-turbo"
    }
    var isFlux3: Bool { canonical == "flux3-image-klein" }
    var isIdeogram46: Bool { canonical == "ideogram-4.6" }
    var isCFGFreeDual: Bool { isFlux3 || isIdeogram46 }
    var isDual: Bool { isQwen21 || isCFGFreeDual }
    var isZImageTurbo: Bool { canonical == "z-image-turbo" }
    var usesBundleParameters: Bool { isQwen21 || isCFGFreeDual }
    static func usesBundleParameters(_ canonical: String?) -> Bool {
        Self(canonical: canonical).usesBundleParameters
    }
    var estimatesAreAdvisory: Bool { isCFGFreeDual }
    var supportsGuidance: Bool { !isCFGFreeDual && !isZImageTurbo }
    var supportsEditNegativePrompt: Bool { !isQwen21 && !isCFGFreeDual }
    var supportsEditStrength: Bool { !isQwen21 && !isCFGFreeDual }
    var dimensionMultiple: Int { isQwen21 ? 32 : 16 }
    // App capacity policy: prior REST limits protected against OOM/watchdog.
    // Q21 evidence covers 2048², so admit that envelope explicitly, never round.
    static let q21MaximumDimension = 2048

    static func capabilities(kind: String, canonical: String?, supportsLoRA: Bool = false)
        -> ImageModelCapabilities
    {
        let cfgFreeDual = canonical == "flux3-image-klein" || canonical == "ideogram-4.6"
        let turbo = canonical == "z-image-turbo"
        let dual = isQwen21Family(canonical) || cfgFreeDual
        return ImageModelCapabilities(
            textToImage: kind == "imageGen" || dual,
            imageEdit: kind == "imageEdit" || dual,
            upscale: kind == "imageUpscale",
            negativePrompt: !cfgFreeDual && !turbo && (kind == "imageGen" || kind == "imageEdit"),
            editNegativePrompt: !dual && !turbo && (kind == "imageGen" || kind == "imageEdit"),
            editStrength: !dual,
            dimensionMultiple: isQwen21Family(canonical) ? 32 : 16,
            mask: false,
            multipleSourceImages: canonical == "qwen-image-edit" || dual,
            lora: supportsLoRA
        )
    }

    static func supports(_ kind: String, capabilities: ImageModelCapabilities) -> Bool {
        switch kind {
        case "imageGen": return capabilities.textToImage
        case "imageEdit": return capabilities.imageEdit
        case "imageUpscale": return capabilities.upscale
        default: return false
        }
    }

    func validate(
        width: Int?, height: Int?, isEdit: Bool, guidance: Float,
        negativePrompt: String?, strength: Float? = nil, hasMask: Bool = false,
        sourceCount: Int = 0, steps: Int? = nil, outputFormat: ImageOutputFormat? = nil
    ) throws {
        // Older families keep their existing adapter contract. The Q21 rules
        // describe this port's actual support, rather than coercing requests.
        if isCFGFreeDual {
            let label = isIdeogram46 ? "Ideogram 4.6" : "FLUX 3"
            // Fallback when a bundle's runtime metadata is unavailable. These are
            // the stamped architecture limits, with no RAM estimate refusal.
            if let steps, steps < 1 { throw ImageGenerationError.invalidRequest("steps must be positive") }
            for side in [width, height].compactMap({ $0 }) {
                guard (64...4096).contains(side), side % 16 == 0 else {
                    throw ImageGenerationError.invalidRequest("\(label) dimensions must be multiples of 16 from 64 through 4096")
                }
            }
            if let outputFormat, outputFormat != .png { throw ImageGenerationError.invalidRequest("\(label) supports PNG output only") }
            if isEdit {
                guard (1...10).contains(sourceCount), !hasMask, strength == nil || strength == 1 else {
                    throw ImageGenerationError.invalidRequest("\(label) edits require 1...10 ordered references, no mask, and omitted strength or 1")
                }
            }
            // No unconditional branch exists; negative prompts are accepted.
            return
        }
        guard isQwen21 else { return }
        try Self.validateQwen21Steps(steps)
        if let outputFormat, outputFormat != .png {
            throw ImageGenerationError.invalidRequest("Qwen-Image-2.1 supports PNG output only")
        }
        for value in [width, height].compactMap({ $0 }) {
            guard (32...Self.q21MaximumDimension).contains(value), value % 32 == 0 else {
                throw ImageGenerationError.invalidRequest("Qwen-Image-2.1 dimensions must be multiples of 32 from 32 through 2048")
            }
        }
        guard guidance.isFinite else {
            throw ImageGenerationError.invalidRequest("guidance must be finite")
        }
        let hasNegative = !(negativePrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if isEdit {
            guard (1...4).contains(sourceCount) else {
                throw ImageGenerationError.invalidRequest("this app supports one to four ordered source images")
            }
            guard !hasMask else {
                throw ImageGenerationError.invalidRequest("Qwen-Image-2.1 masks are not wired yet")
            }
            guard !hasNegative else {
                throw ImageGenerationError.invalidRequest("Qwen-Image-2.1 edit negative prompts are not exposed by this engine")
            }
            if let strength, strength != 1 {
                throw ImageGenerationError.invalidRequest("Qwen-Image-2.1 edit strength below 1 is not implemented; omit strength")
            }
        } else if hasNegative, guidance <= 1 {
            throw ImageGenerationError.invalidRequest("Qwen-Image-2.1 negative prompts require explicit guidance above 1")
        }
    }

    static func validateQwen21Steps(_ steps: Int?) throws {
        if let steps, !(2...50).contains(steps) {
            throw ImageGenerationError.invalidRequest("Qwen-Image-2.1 steps must be from 2 through 50")
        }
    }

    func editStrength(_ explicit: Float?, supportsPartialDenoising: Bool? = nil) -> Float {
        // Reference-conditioning engines can accept an omitted strength but
        // reject the legacy partial-denoising default. Honor their declared
        // contract without rewriting an explicit caller value.
        explicit ?? (supportsPartialDenoising == false || usesBundleParameters ? 1 : 0.75)
    }

    /// UI snapping uses declared runtime bounds; it never adds a pixel/RAM cap.
    func snappedDimension(_ value: Int, limits: ImageRequestLimits?) -> Int {
        let multiple = limits?.dimensionMultiple ?? dimensionMultiple
        let minimum = limits?.minimumDimension ?? (isCFGFreeDual ? 64 : multiple)
        let maximum = limits?.maximumDimension ?? (isCFGFreeDual ? 4096 : Int.max)
        let bounded = min(maximum, max(minimum, value))
        let lower = bounded / multiple * multiple
        let rounded = bounded - lower >= (multiple + 1) / 2 && lower <= maximum - multiple ? lower + multiple : lower
        return max(minimum, min(maximum, rounded))
    }

    static func licenseLabel(canonical: String?) -> String? {
        switch canonical {
        case "qwen-image-2.1", "qwen-image-2.1-turbo": return L("Research / non-commercial license")
        case "flux3-image-klein": return L("FLUX Kommunity (non-commercial)")
        case "ideogram", "ideogram-4.6": return L("Non-commercial license")
        default: return nil
        }
    }

    /// Chip-sized form of `licenseLabel`; the full label is its tooltip.
    static func shortLicenseLabel(canonical: String?) -> String? {
        licenseLabel(canonical: canonical) == nil ? nil : L("Non-commercial")
    }

    /// Display-only catalog identity; actual load routing stays in the engine.
    static func catalogCanonical(_ name: String) -> String? {
        let name = name.lowercased().replacingOccurrences(of: ".", with: "-")
            .replacingOccurrences(of: "_", with: "-")
        if name.contains("qwen-image-2-1") || name.contains("qwen-image-21") || name.contains("qwenimage21") {
            return name.contains("turbo") ? "qwen-image-2.1-turbo" : "qwen-image-2.1"
        }
        if name.contains("flux3") || name.contains("flux-3") {
            return name.split(separator: "-").contains("base") ? nil : "flux3-image-klein"
        }
        if name.contains("ideogram-4-6") || name.contains("ideogram46") || name.contains("ideogram-46") {
            return "ideogram-4.6"
        }
        if name.contains("ideogram") { return "ideogram" }
        return nil
    }
}
