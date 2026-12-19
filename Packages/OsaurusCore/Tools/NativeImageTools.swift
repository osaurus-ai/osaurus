//
//  NativeImageTools.swift
//  osaurus
//
//  Built-in tool surface for agent-launched native image jobs. One `image`
//  tool serves BOTH generation and editing: when `source_paths` is provided the
//  job edits those images, otherwise it generates a fresh one. The thin tool
//  parses + validates arguments and hands a configured `ImageSubagentKind` to
//  the shared `SubagentSession` host (recursion guard, live feed, compact
//  result, telemetry); the kind owns model resolution, permission, and the job.
//

import Foundation

public final class ImageTool: OsaurusTool, @unchecked Sendable {
    public let name = "image"

    /// Shared description (gen + edit), also shown in the permission prompt by
    /// the kind. Used when a ready edit model is installed.
    public static let toolDescription =
        "Create or edit an image with the user's configured image model. To create, call with a "
        + "`prompt`. To edit an existing image, also pass `source_paths` (one to four local image "
        + "paths from prior results or attachments) — that switches the tool into edit mode. The "
        + "result is shown to the user automatically; do NOT call share_artifact on it."

    /// Generation-only description, used when NO ready edit model is installed.
    /// Drops every edit affordance so the schema never offers an edit the
    /// runtime can't perform. Paired with `generationOnlyParameters`.
    public static let generationOnlyToolDescription =
        "Create an image with the user's configured image model: call with a `prompt`. The result is "
        + "shown to the user automatically; do NOT call share_artifact on it."

    public var description: String { Self.toolDescription }

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "prompt": .object([
                "type": .string("string"),
                "description": .string(
                    "What to create, or — when `source_paths` is set — how to transform the source image(s)."
                ),
            ]),
            "source_paths": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "description": .string(
                    "Optional ordered local source image paths from prior results or attachments, within the selected model’s reference limit. "
                        + "Providing this switches the tool into EDIT mode; omit it to generate a new image."
                ),
            ]),
            "model": .object([
                "type": .string("string"),
                "description": .string("Optional configured image model id. Omit to use the default."),
            ]),
            "negative_prompt": .object([
                "type": .string("string"),
                "description": .string("Optional negative prompt."),
            ]),
            "width": .object(["type": .string("integer"), "description": .string("Optional width in pixels.")]),
            "height": .object(["type": .string("integer"), "description": .string("Optional height in pixels.")]),
            "aspect_ratio": .object([
                "type": .string("string"),
                "description": .string("Optional aspect ratio for remote image models (e.g. \"1:1\", \"16:9\", \"9:16\", \"4:3\")."),
            ]),
            "resolution": .object([
                "type": .string("string"),
                "description": .string("Optional output resolution tier for remote image models (e.g. \"1K\", \"2K\", \"4K\", \"8K\")."),
            ]),
            "background": .object([
                "type": .string("string"),
                "enum": .array([.string("auto"), .string("opaque"), .string("transparent")]),
                "description": .string("Optional background mode for remote image models that support transparency."),
            ]),
            "task": .object([
                "type": .string("string"),
                "enum": .array([.string("generate"), .string("upscale"), .string("svg_layering")]),
                "description": .string("Optional remote image task mode (standard generate, upscale, or layered svg_layering)."),
            ]),
            "thinking_level": .object([
                "type": .string("string"),
                "enum": .array([.string("minimal"), .string("medium"), .string("high")]),
                "description": .string("Optional reasoning effort for remote image models that support thinking (e.g. Nano Banana 3)."),
            ]),
            "turbo": .object([
                "type": .string("boolean"),
                "description": .string("Optional fast/turbo tier toggle (e.g. MiniMax H3 Highspeed, Krea 2 Turbo)."),
            ]),
            "prompt_optimizer": .object([
                "type": .string("boolean"),
                "description": .string("Optional provider prompt optimization (MiniMax H3)."),
            ]),
            "creativity": .object([
                "type": .string("string"),
                "description": .string("Optional Krea creativity preset (e.g. low, medium, high)."),
            ]),
            "intensity": .object(["type": .string("integer"), "description": .string("Optional Krea intensity control.")]),
            "complexity": .object(["type": .string("integer"), "description": .string("Optional Krea complexity control.")]),
            "movement": .object(["type": .string("integer"), "description": .string("Optional Krea movement control.")]),
            "steps": .object(["type": .string("integer"), "description": .string("Optional denoise step count.")]),
            "guidance": .object(["type": .string("number"), "description": .string("Optional guidance scale.")]),
            "sampler": .object(["type": .string("string"), "description": .string("Local model sampler; omit for the bundle default.")]),
            "scheduler": .object(["type": .string("string"), "description": .string("Local model timestep schedule; omit for the bundle default.")]),
            "shift": .object(["type": .string("number"), "description": .string("Local model timestep shift, where supported.")]),
            "adapters": .object([
                "type": .string("array"), "description": .string("Local LoRA safetensor adapters; omit to use base weights."),
                "items": .object(["type": .string("object"), "required": .array([.string("url")]),
                    "properties": .object([
                        "url": .object(["type": .string("string"), "description": .string("Local file:// URL of a safetensors adapter")]),
                        "scale": .object(["type": .string("number"), "description": .string("Adapter strength, default 1; zero disables it")]),
                        "target": .object(["type": .string("string"), "enum": .array([.string("transformer"), .string("textEncoder"), .string("both")])])])])]),
            "preview_interval": .object(["type": .string("integer"), "description": .string("Local generation/edit: optional positive step interval for progress previews.")]),
            "preview_max_pixel": .object(["type": .string("integer"), "description": .string("Maximum preview side in pixels, 16...1024; default 256.")]),
            "strength": .object([
                "type": .string("number"),
                "description": .string("Optional edit strength, 0...1 (edit mode only)."),
            ]),
            "seed": .object(["type": .string("integer"), "description": .string("Optional deterministic seed.")]),
            "seeds": .object([
                "type": .string("array"), "items": .object(["type": .string("integer")]),
                "description": .string("Local generation only: explicit seed for each requested image, in order."),
            ]),
            "batch_size": .object([
                "type": .string("integer"),
                "description": .string("Local generation only: requested parallel image count; runtime may lower it to fit."),
            ]),
            "num_images": .object([
                "type": .string("integer"),
                "description": .string("Optional number of images (generation only), 1...8 for local models."),
            ]),
        ]),
        "required": .array([.string("prompt")]),
    ])

    /// Generation-only parameter schema: the full schema minus the edit-only
    /// fields (`source_paths`, `strength`), with the `prompt` description
    /// narrowed to creation. Selected by `resolveTools` / the agent-run path
    /// when no ready edit model is installed, so the model literally cannot
    /// request an edit (no `source_paths` to set). Kept as a stored literal so
    /// the rendered schema is byte-stable per availability state for KV reuse.
    public static let generationOnlyParameters: JSONValue = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "prompt": .object([
                "type": .string("string"),
                "description": .string("What to create."),
            ]),
            "model": .object([
                "type": .string("string"),
                "description": .string("Optional configured image model id. Omit to use the default."),
            ]),
            "negative_prompt": .object([
                "type": .string("string"),
                "description": .string("Optional negative prompt."),
            ]),
            "width": .object(["type": .string("integer"), "description": .string("Optional width in pixels.")]),
            "height": .object(["type": .string("integer"), "description": .string("Optional height in pixels.")]),
            "aspect_ratio": .object([
                "type": .string("string"),
                "description": .string("Optional aspect ratio for remote image models (e.g. \"1:1\", \"16:9\", \"9:16\", \"4:3\")."),
            ]),
            "resolution": .object([
                "type": .string("string"),
                "description": .string("Optional output resolution tier for remote image models (e.g. \"1K\", \"2K\", \"4K\", \"8K\")."),
            ]),
            "background": .object([
                "type": .string("string"),
                "enum": .array([.string("auto"), .string("opaque"), .string("transparent")]),
                "description": .string("Optional background mode for remote image models that support transparency."),
            ]),
            "task": .object([
                "type": .string("string"),
                "enum": .array([.string("generate"), .string("upscale"), .string("svg_layering")]),
                "description": .string("Optional remote image task mode (standard generate, upscale, or layered svg_layering)."),
            ]),
            "thinking_level": .object([
                "type": .string("string"),
                "enum": .array([.string("minimal"), .string("medium"), .string("high")]),
                "description": .string("Optional reasoning effort for remote image models that support thinking (e.g. Nano Banana 3)."),
            ]),
            "turbo": .object([
                "type": .string("boolean"),
                "description": .string("Optional fast/turbo tier toggle (e.g. MiniMax H3 Highspeed, Krea 2 Turbo)."),
            ]),
            "prompt_optimizer": .object([
                "type": .string("boolean"),
                "description": .string("Optional provider prompt optimization (MiniMax H3)."),
            ]),
            "creativity": .object([
                "type": .string("string"),
                "description": .string("Optional Krea creativity preset (e.g. low, medium, high)."),
            ]),
            "intensity": .object(["type": .string("integer"), "description": .string("Optional Krea intensity control.")]),
            "complexity": .object(["type": .string("integer"), "description": .string("Optional Krea complexity control.")]),
            "movement": .object(["type": .string("integer"), "description": .string("Optional Krea movement control.")]),
            "steps": .object(["type": .string("integer"), "description": .string("Optional denoise step count.")]),
            "guidance": .object(["type": .string("number"), "description": .string("Optional guidance scale.")]),
            "sampler": .object(["type": .string("string"), "description": .string("Local model sampler; omit for the bundle default.")]),
            "scheduler": .object(["type": .string("string"), "description": .string("Local model timestep schedule; omit for the bundle default.")]),
            "shift": .object(["type": .string("number"), "description": .string("Local model timestep shift, where supported.")]),
            "adapters": .object([
                "type": .string("array"), "description": .string("Local LoRA safetensor adapters; omit to use base weights."),
                "items": .object(["type": .string("object"), "required": .array([.string("url")]),
                    "properties": .object([
                        "url": .object(["type": .string("string"), "description": .string("Local file:// URL of a safetensors adapter")]),
                        "scale": .object(["type": .string("number"), "description": .string("Adapter strength, default 1; zero disables it")]),
                        "target": .object(["type": .string("string"), "enum": .array([.string("transformer"), .string("textEncoder"), .string("both")])])])])]),
            "preview_interval": .object(["type": .string("integer"), "description": .string("Local generation/edit: optional positive step interval for progress previews.")]),
            "preview_max_pixel": .object(["type": .string("integer"), "description": .string("Maximum preview side in pixels, 16...1024; default 256.")]),
            "seed": .object(["type": .string("integer"), "description": .string("Optional deterministic seed.")]),
            "seeds": .object([
                "type": .string("array"), "items": .object(["type": .string("integer")]),
                "description": .string("Local generation only: explicit seed for each requested image, in order."),
            ]),
            "batch_size": .object([
                "type": .string("integer"),
                "description": .string("Local generation only: requested parallel image count; runtime may lower it to fit."),
            ]),
            "num_images": .object([
                "type": .string("integer"),
                "description": .string("Optional number of images, 1...8 for local models."),
            ]),
        ]),
        "required": .array([.string("prompt")]),
    ])

    /// The generation-only `image` spec (no edit fields, generation-only
    /// description). The single builder both surfacing paths use to swap the
    /// tool when no ready edit model exists, so the native chat and agent-run
    /// schemas stay in parity. Internal (not `public`) because `Tool` is an
    /// internal type and both call sites live in this module.
    static func generationOnlySpec() -> Tool {
        Tool(
            type: "function",
            function: ToolFunction(
                name: "image",
                description: generationOnlyToolDescription,
                parameters: generationOnlyParameters
            )
        )
    }

    public init() {}

    public var bypassRegistryTimeout: Bool { true }

    public func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let requestedTask = Self.optionalString(args["task"])?.lowercased()
        let prompt: String
        if requestedTask == "upscale" {
            prompt = Self.optionalString(args["prompt"]) ?? ""
        } else {
            let promptReq = requireString(args, "prompt", expected: "non-empty image prompt", tool: name)
            guard case .value(let requiredPrompt) = promptReq else { return promptReq.failureEnvelope ?? "" }
            prompt = requiredPrompt
        }

        var params = Self.buildParams(args: args, prompt: prompt)
        struct BatchArguments: Decodable { let seeds: [UInt64]?; let batch_size: Int?; let num_images: Int?; let sampler: String?; let scheduler: String?; let shift: Float?; let preview_interval: Int?; let preview_max_pixel: Int?; let adapters: [ImageAdapterParameters]? }
        let batch: BatchArguments
        do { batch = try JSONDecoder().decode(BatchArguments.self, from: Data(argumentsJSON.utf8)) }
        catch {
            return ToolEnvelope.failure(kind: .invalidArgs,
                message: "Invalid image parameters: seeds must be unsigned integers; counts must be integers; sampler/scheduler must be strings and shift a number.",
                tool: name)
        }
        params.seeds = batch.seeds
        params.batchSize = batch.batch_size
        params.numImages = batch.num_images
        params.sampler = batch.sampler
        params.scheduler = batch.scheduler
        params.shift = batch.shift
        params.previewInterval = batch.preview_interval
        params.previewMaxPixel = batch.preview_max_pixel
        params.adapters = batch.adapters ?? []
        return await SubagentSession.run(
            ImageSubagentKind(params: params, argumentsJSON: argumentsJSON),
            tool: name
        )
    }

    /// Build the parsed/validated `image` job params from a decoded argument
    /// dictionary. Extracted from `execute` so the `source_paths` → edit routing
    /// and clamping are covered model-free. `source_paths` presence (after
    /// trimming + dropping empties) is the single switch into edit mode.
    static func buildParams(args: [String: Any], prompt: String) -> ImageJobParams {
        let sourcePaths =
            ArgumentCoercion.stringArray(args["source_paths"])?
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []

        return ImageJobParams(
            prompt: prompt,
            sourcePaths: sourcePaths,
            model: optionalString(args["model"]),
            negativePrompt: optionalString(args["negative_prompt"]),
            width: ArgumentCoercion.int(args["width"]).map(clampedDimension),
            height: ArgumentCoercion.int(args["height"]).map(clampedDimension),
            aspectRatio: optionalString(args["aspect_ratio"]),
            resolution: optionalString(args["resolution"]),
            background: optionalString(args["background"]),
            task: optionalString(args["task"]),
            thinkingLevel: optionalString(args["thinking_level"]),
            turbo: args["turbo"] as? Bool,
            promptOptimizer: args["prompt_optimizer"] as? Bool,
            creativity: optionalString(args["creativity"]),
            intensity: ArgumentCoercion.int(args["intensity"]),
            complexity: ArgumentCoercion.int(args["complexity"]),
            movement: ArgumentCoercion.int(args["movement"]),
            steps: ArgumentCoercion.int(args["steps"]).map { min(50, max(1, $0)) },
            guidance: optionalFloat(args["guidance"]).map { min(20, max(0, $0)) },
            strength: optionalFloat(args["strength"]),
            seed: optionalUInt64(args["seed"]),
            numImages: ArgumentCoercion.int(args["num_images"]),
            seeds: (args["seeds"] as? [Any])?.compactMap(optionalUInt64),
            batchSize: ArgumentCoercion.int(args["batch_size"]),
            sampler: optionalString(args["sampler"]), scheduler: optionalString(args["scheduler"]),
            shift: optionalFloat(args["shift"]),
            previewInterval: ArgumentCoercion.int(args["preview_interval"]),
            previewMaxPixel: ArgumentCoercion.int(args["preview_max_pixel"])
        )
    }

    /// Re-read the original typed fields only after a local bundle's canonical
    /// metadata resolves. This recovers Q21 values lost by the legacy clamps;
    /// no requested/display-name inference or remote-policy changes are made.
    static func paramsForResolvedLocalModel(_ legacy: ImageJobParams, argumentsJSON: String,
        canonical: String?, defaultGuidance: Float?) throws -> ImageJobParams
    {
        let raw: Qwen21Arguments
        do { raw = try JSONDecoder().decode(Qwen21Arguments.self, from: Data(argumentsJSON.utf8)) }
        catch { throw ImageGenerationError.invalidRequest("invalid explicit image tool parameter: \(error)") }
        if let format = raw.output_format, format.lowercased() != "png" {
            throw ImageGenerationError.invalidRequest("Local image models support PNG output only")
        }
        let paths = raw.source_paths?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? []
        if raw.source_paths != nil, (paths.isEmpty || paths.contains(where: \.isEmpty)) {
            throw ImageGenerationError.invalidRequest("source_paths must contain non-empty paths")
        }
        if raw.strength != nil, paths.isEmpty {
            throw ImageGenerationError.invalidRequest("strength is an edit-only parameter")
        }
        if raw.mask != nil {
            throw ImageGenerationError.invalidRequest("the image tool does not support masks")
        }
        return ImageJobParams(prompt: legacy.prompt, sourcePaths: paths, model: legacy.model,
            negativePrompt: raw.negative_prompt, width: raw.width, height: raw.height,
            steps: raw.steps, guidance: raw.guidance, strength: raw.strength,
            seed: raw.seed, numImages: raw.num_images, seeds: raw.seeds, batchSize: raw.batch_size,
            sampler: raw.sampler, scheduler: raw.scheduler, shift: raw.shift,
            previewInterval: raw.preview_interval, previewMaxPixel: raw.preview_max_pixel, adapters: raw.adapters ?? [])
    }

    private struct Qwen21Arguments: Decodable {
        let source_paths: [String]?
        let negative_prompt: String?
        let width: Int?
        let height: Int?
        let steps: Int?
        let guidance: Float?
        let strength: Float?
        let seed: UInt64?
        let num_images: Int?
        let seeds: [UInt64]?
        let batch_size: Int?
        let sampler: String?
        let scheduler: String?
        let shift: Float?
        let preview_interval: Int?
        let preview_max_pixel: Int?
        let adapters: [ImageAdapterParameters]?
        let mask: String?
        let output_format: String?

        enum CodingKeys: String, CodingKey {
            case source_paths, negative_prompt, width, height, steps, guidance, strength, seed, num_images, seeds, batch_size, sampler, scheduler, shift, preview_interval, preview_max_pixel, adapters, mask, output_format
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            source_paths = try c.decodeIfPresent([String].self, forKey: .source_paths)
            negative_prompt = try c.decodeIfPresent(String.self, forKey: .negative_prompt)
            width = try c.decodeIfPresent(Int.self, forKey: .width)
            height = try c.decodeIfPresent(Int.self, forKey: .height)
            steps = try c.decodeIfPresent(Int.self, forKey: .steps)
            guidance = try c.decodeIfPresent(Float.self, forKey: .guidance)
            strength = try c.decodeIfPresent(Float.self, forKey: .strength)
            num_images = try c.decodeIfPresent(Int.self, forKey: .num_images)
            seeds = try c.decodeIfPresent([UInt64].self, forKey: .seeds)
            batch_size = try c.decodeIfPresent(Int.self, forKey: .batch_size)
            sampler = try c.decodeIfPresent(String.self, forKey: .sampler)
            scheduler = try c.decodeIfPresent(String.self, forKey: .scheduler)
            shift = try c.decodeIfPresent(Float.self, forKey: .shift)
            preview_interval = try c.decodeIfPresent(Int.self, forKey: .preview_interval)
            preview_max_pixel = try c.decodeIfPresent(Int.self, forKey: .preview_max_pixel)
            adapters = try c.decodeIfPresent([ImageAdapterParameters].self, forKey: .adapters)
            mask = try c.decodeIfPresent(String.self, forKey: .mask)
            output_format = try c.decodeIfPresent(String.self, forKey: .output_format)
            if !c.contains(.seed) {
                seed = nil
            } else if try c.decodeNil(forKey: .seed) {
                seed = nil
            } else if let value = try? c.decode(UInt64.self, forKey: .seed) {
                seed = value
            } else {
                let text = try c.decode(String.self, forKey: .seed)
                guard let value = UInt64(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw ImageGenerationError.invalidRequest("seed must be an unsigned 64-bit integer")
                }
                seed = value
            }
        }
    }

    // MARK: - Argument coercion

    private static func optionalString(_ raw: Any?) -> String? {
        guard let value = raw as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func optionalUInt64(_ raw: Any?) -> UInt64? {
        if let int = ArgumentCoercion.int(raw), int >= 0 {
            return UInt64(int)
        }
        if let string = raw as? String {
            return UInt64(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func optionalFloat(_ raw: Any?) -> Float? {
        if let float = raw as? Float { return float }
        if let double = raw as? Double { return Float(double) }
        if let number = raw as? NSNumber { return number.floatValue }
        if let string = raw as? String {
            return Float(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func clampedDimension(_ value: Int) -> Int {
        let bounded = min(4096, max(256, value))
        let rounded = (bounded / 16) * 16
        return max(256, rounded)
    }
}
