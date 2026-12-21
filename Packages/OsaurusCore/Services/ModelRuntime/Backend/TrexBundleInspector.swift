//
//  TrexBundleInspector.swift
//  osaurus
//
//  Zero-GPU-load model bundle inspector and JSON Schema validator backed by
//  TrexLM FFI (API v9). Inspects GGUF, EXL3, NVFP4, MXFP4/8, JANG*, MLX,
//  Bonsai, embedding, decision, and multimodal bundles from headers and JSON
//  metadata alone without touching GPU memory.
//

import Foundation

#if canImport(TrexLM)
import TrexLM

public struct TrexBundleInspector: LocalBundleInspector, Sendable {
    public static let shared = TrexBundleInspector()

    public var engine: LocalInferenceEngine { .trex }

    public init() {}

    /// Validates and compiles a JSON Schema string via TREX's native grammar
    /// compiler without loading a model or touching the GPU.
    public static func validateJsonSchema(_ schemaJSON: String) throws {
        try TrexLM.validateJsonSchema(schemaJSON)
    }

    /// Returns the raw TREX FFI inspection report for `directory`.
    public func inspectRaw(directory: URL) throws -> TrexBundleInspection {
        try TrexLM.inspectModelDirectory(directory.path)
    }

    /// Inspects `directory` from config/header metadata without allocating GPU
    /// memory, returning an engine-neutral `LocalBundleInspection`.
    public func inspect(directory: URL) throws -> LocalBundleInspection {
        let raw = try TrexLM.inspectModelDirectory(directory.path)
        return Self.mapInspection(raw, directory: directory)
    }

    /// Fast zero-GPU predicate indicating whether TREX can load the bundle at
    /// `directory`.
    public func canLoad(directory: URL) -> Bool {
        guard let raw = try? TrexLM.inspectModelDirectory(directory.path) else {
            return false
        }
        return raw.supported
    }

    // MARK: - Pure Mapping Helpers

    static func mapInspection(
        _ raw: TrexBundleInspection,
        directory: URL
    ) -> LocalBundleInspection {
        let format = mapFormat(raw.weightFormat)
        let isAvailable: (TrexModalityStatus) -> Bool = { status in
            status == .loaded || status == .presentOnDisk
        }
        let kindLower = raw.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isEmbedding = kindLower.contains("embed")
        let isDecision = kindLower.contains("decision")
        let isImageGen = kindLower == "image" || kindLower.contains("image_gen") || kindLower.contains("diffusion")
        let isVideoGen = kindLower == "video" || kindLower.contains("video_gen")

        let modalities = LocalBundleModalities(
            text: isAvailable(raw.modalities.text),
            vision: isAvailable(raw.modalities.vision),
            audio: isAvailable(raw.modalities.audio),
            video: isAvailable(raw.modalities.video),
            imageGeneration: isImageGen,
            videoGeneration: isVideoGen,
            embedding: isEmbedding,
            decision: isDecision
        )

        let gpuBytes: UInt64 =
            raw.totalWeightBytes >= raw.ssdResidentBytes
            ? (raw.totalWeightBytes - raw.ssdResidentBytes)
            : 0

        let bundledDrafterKind = raw.speculationBundledDrafter?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDrafterKind = (bundledDrafterKind?.isEmpty == false) ? bundledDrafterKind : nil
        let bundledDrafterDir: URL? = resolvedDrafterKind.flatMap { kind in
            let lower = kind.lowercased()
            let subdirs: [String]
            if lower.contains("dflash") {
                subdirs = ["dflash2", "dflash"]
            } else if lower.contains("dspark") {
                subdirs = ["dspark"]
            } else if lower.contains("eagle") {
                subdirs = ["eagle3", "eagle"]
            } else {
                subdirs = [lower]
            }
            for sub in subdirs {
                let candidate = directory.appendingPathComponent(sub, isDirectory: true)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
            return nil
        }

        let speculation = LocalBundleSpeculationCapability(
            supportsNativeMTP: raw.speculationNativeMtp,
            nativeMTPHeadCount: raw.speculationNativeMtp ? 1 : nil,
            bundledDrafterKind: resolvedDrafterKind,
            bundledDrafterDirectory: bundledDrafterDir
        )

        let reasoning = LocalBundleReasoningCapability(
            supportsThinking: raw.supportsThinking,
            hasEnableThinkingKwarg: raw.thinkingToggleable,
            defaultThinkingOn: raw.supportsThinking,
            declaredDefaultThinkingOn: nil,
            preservesOmittedThinking: raw.preservesOmittedThinking,
            templateInjectsThinkTag: false,
            reasoningEffortLevels: raw.reasoningEfforts
        )

        let supportedEngines: Set<LocalInferenceEngine> = raw.supported ? [.trex] : []

        return LocalBundleInspection(
            directory: directory,
            modelType: raw.modelType.isEmpty ? nil : raw.modelType,
            format: format,
            supportedEngines: supportedEngines,
            modalities: modalities,
            totalWeightBytes: raw.totalWeightBytes,
            gpuResidentWeightBytes: gpuBytes,
            ssdResidentBytes: raw.ssdResidentBytes,
            speculation: speculation,
            reasoning: reasoning,
            contextLength: raw.contextLength.map(Int.init)
        )
    }

    static func mapFormat(_ rawFormat: String) -> LocalBundleFormat {
        let normalized = rawFormat
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")

        if normalized.isEmpty { return .unknown }
        if normalized.contains("janght") { return .janght }
        if normalized.contains("jangtq") || normalized.contains("mxtq") { return .jangtq }
        if normalized.contains("jangh") { return .jangh }
        if normalized.contains("jang") { return .jang }
        if normalized.contains("gguf") { return .gguf }
        if normalized.contains("exl3") { return .exl3 }
        if normalized.contains("nvfp4") { return .nvfp4 }
        if normalized.contains("mxfp4") { return .mxfp4 }
        if normalized.contains("mxfp8") { return .mxfp8 }
        if normalized.contains("fp8") { return .fp8 }
        if normalized.contains("bonsai") { return .bonsai }
        if normalized.contains("mlx") { return .mlx }
        if normalized.contains("safetensors")
            || normalized == "bf16"
            || normalized == "f16"
            || normalized == "fp16"
            || normalized == "f32"
            || normalized == "fp32"
        {
            return .safetensors
        }
        return .unknown
    }
}
#endif
