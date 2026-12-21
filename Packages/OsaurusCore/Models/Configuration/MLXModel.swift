//
//  MLXModel.swift
//  osaurus
//
//  Created by Terence on 8/17/25.
//

import Foundation
import MLXLMCommon
import SwiftUI
import os

/// Represents an MLX-compatible LLM that can be downloaded and used
struct MLXModel: Identifiable, Codable {
    let id: String
    let name: String
    let description: String
    let downloadURL: String

    /// Whether this model should appear at the top of the suggested models list
    let isTopSuggestion: Bool

    /// Approximate download size in bytes (optional, for display purposes)
    let downloadSizeBytes: Int64?

    /// Files loaded as target weights (top-level safetensors), separate from the full download,
    /// which can include disk-only Engram tables and optional drafter subdirectories.
    let weightSizeBytes: Int64?

    /// Bytes of the download that stay on SSD and are read on demand, never resident in RAM (the Qwen4Exp
    /// n-gram table, `ModelSSDResidency`). `nil` = not known / none. Excluded from the RAM estimate only; the
    /// download-size figure keeps every byte.
    let ssdResidentBytes: Int64?

    /// The model_type from config.json (e.g. "gemma4", "qwen3_5_moe").
    /// Set on curated entries to enable pre-download VLM detection via VLMTypeRegistry.
    let modelType: String?

    /// HF Hub `lastModified` timestamp for this repo, when known.
    /// Used to sort the Recommended tab so newer releases appear near the top.
    let releasedAt: Date?

    /// HF Hub `downloads` count for this repo, when known. Drives the
    /// "Sort by Downloads" option so the most popular models surface first.
    let downloads: Int?

    /// Editorial category for the colored use-case pill (onboarding +
    /// main download grid). Set on curated entries; `nil` on HF
    /// auto-discovered ones, which suppresses the pill.
    let useCase: ModelUseCase?

    /// Publisher-declared task for a not-yet-downloaded decision bundle.
    /// Optional so persisted catalogs from earlier versions still decode.
    private let catalogIsDecision: Bool?

    // When non-nil, pins the model to a specific directory (used by tests).
    // When nil, `localDirectory` resolves dynamically so that user-selected
    // storage path changes are always respected.
    private let rootDirectory: URL?

    /// Absolute path to an externally-discovered model bundle (Hugging Face
    /// cache snapshot, LM Studio, etc.). When set, `localDirectory` returns
    /// it directly instead of reducing the id under the models directory —
    /// external layouts (e.g. `models--org--repo/snapshots/<rev>/`) don't
    /// match the `<root>/<org>/<repo>` shape. The runtime path resolvers
    /// also consult `ExternalModelLocator` for these ids.
    let bundleDirectory: URL?

    /// Human-readable provenance for externally-discovered models
    /// (e.g. "Hugging Face cache", "LM Studio"). `nil` for normal catalog
    /// and Osaurus-downloaded entries.
    let externalSource: String?

    init(
        id: String,
        name: String,
        description: String,
        downloadURL: String,
        isTopSuggestion: Bool = false,
        downloadSizeBytes: Int64? = nil,
        weightSizeBytes: Int64? = nil,
        ssdResidentBytes: Int64? = nil,
        modelType: String? = nil,
        releasedAt: Date? = nil,
        downloads: Int? = nil,
        useCase: ModelUseCase? = nil,
        rootDirectory: URL? = nil,
        bundleDirectory: URL? = nil,
        externalSource: String? = nil,
        isDecision: Bool = false
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.downloadURL = downloadURL
        self.isTopSuggestion = isTopSuggestion
        self.downloadSizeBytes = downloadSizeBytes
        self.weightSizeBytes = weightSizeBytes
        self.ssdResidentBytes = ssdResidentBytes
        self.modelType = modelType
        self.releasedAt = releasedAt
        self.downloads = downloads
        self.useCase = useCase
        self.rootDirectory = rootDirectory
        self.bundleDirectory = bundleDirectory
        self.externalSource = externalSource
        self.catalogIsDecision = isDecision ? true : nil
    }

    /// Returns a copy with `downloadSizeBytes` overridden. Used to fold in
    /// the per-repo `usedStorage` value HF returns from
    /// `/api/models/<id>?expand[]=usedStorage`, so the size chip renders
    /// for repo ids whose names don't carry a parseable parameter token.
    func withDownloadSize(_ bytes: Int64?) -> MLXModel {
        guard let bytes else { return self }
        return MLXModel(
            id: id,
            name: name,
            description: description,
            downloadURL: downloadURL,
            isTopSuggestion: isTopSuggestion,
            downloadSizeBytes: bytes,
            weightSizeBytes: weightSizeBytes,
            ssdResidentBytes: ssdResidentBytes,
            modelType: modelType,
            releasedAt: releasedAt,
            downloads: downloads,
            useCase: useCase,
            rootDirectory: rootDirectory,
            bundleDirectory: bundleDirectory,
            externalSource: externalSource,
            isDecision: catalogIsDecision == true
        )
    }

    /// True when this entry came out of local or external bundle discovery:
    /// it knows where its bundle lives (`bundleDirectory`), is pinned to a
    /// root (`rootDirectory`), or carries external provenance. A catalog
    /// suggestion for the same id has none of these and resolves to the
    /// managed models directory, where an externally installed bundle is
    /// not. Pure structural evidence, no disk probe: `isDownloaded` still
    /// decides whether the bundle is complete.
    var hasLocalInstallationEvidence: Bool {
        bundleDirectory != nil || rootDirectory != nil || externalSource != nil
    }

    /// True when the files belong to another app or a user folder Osaurus
    /// only reads (Hugging Face cache, LM Studio, a custom model folder).
    /// Those get Reveal in Finder, never an unlink. `bundleDirectory` alone
    /// is not evidence: the managed-folder scan sets it on Osaurus's own
    /// downloads too.
    var isExternallyOwned: Bool { externalSource != nil }

    /// Preserve catalog/editorial metadata while folding in authoritative
    /// facts from a bundle that is actually present on disk. This keeps a
    /// curated card's name, description, release data, and use-case badge,
    /// but replaces stale Hub download size with the installed bundle's real
    /// weight size and preserves an external bundle path when applicable.
    /// The caller must pass output from local/external bundle discovery; this
    /// intentionally does not consult `isDownloaded`, whose process cache may
    /// have been populated before the background scan completed.
    ///
    /// Only the byte count is gated on the bundle having a readable size.
    /// The directory and provenance carry regardless: a bundle whose weight
    /// size could not be read (no index, unusual shard names) is still the
    /// installed copy, and dropping its path here made the installed entry
    /// resolve to the managed directory and report not-downloaded.
    func mergingLocalInstallationMetadata(from local: MLXModel) -> MLXModel {
        guard id.caseInsensitiveCompare(local.id) == .orderedSame else { return self }
        let localBytes: Int64? = {
            guard let bytes = local.downloadSizeBytes, bytes > 0 else { return nil }
            return bytes
        }()
        return MLXModel(
            id: id,
            name: name,
            description: description,
            downloadURL: downloadURL,
            isTopSuggestion: isTopSuggestion,
            downloadSizeBytes: localBytes ?? downloadSizeBytes,
            weightSizeBytes: local.weightSizeBytes ?? localBytes ?? weightSizeBytes,
            ssdResidentBytes: local.hasLocalInstallationEvidence
                ? local.ssdResidentBytes : (local.ssdResidentBytes ?? ssdResidentBytes),
            modelType: local.modelType ?? modelType,
            releasedAt: releasedAt,
            downloads: downloads,
            useCase: useCase,
            rootDirectory: local.rootDirectory ?? rootDirectory,
            bundleDirectory: local.bundleDirectory ?? bundleDirectory,
            externalSource: local.externalSource ?? externalSource,
            isDecision: catalogIsDecision == true || local.catalogIsDecision == true
        )
    }

    /// Measure top-level weight files, resolving Hugging Face shard/directory symlinks. Index
    /// `total_size` describes tensor payloads and may be stale after conversion; real file sizes win.
    /// No tensor payloads are read, and draft subdirectories are not priced as resident target weights.
    nonisolated static func localBundleWeightSizeBytes(at directory: URL) -> Int64? {
        let fm = FileManager.default
        let root = directory.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            if root.pathExtension.lowercased() == "gguf",
                let values = try? root.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                values.isRegularFile == true, let size = values.fileSize, size > 0
            {
                return Int64(size)
            }
            return nil
        }
        if let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            let shards = entries.filter { $0.pathExtension.lowercased() == "safetensors" }
            if !shards.isEmpty {
                var total: Int64 = 0
                for shard in shards {
                    guard
                        let values = try? shard.resolvingSymlinksInPath().resourceValues(
                            forKeys: [.isRegularFileKey, .fileSizeKey]),
                        values.isRegularFile == true, let size = values.fileSize, size > 0
                    else { return nil }
                    let sum = total.addingReportingOverflow(Int64(size))
                    guard !sum.overflow else { return nil }
                    total = sum.partialValue
                }
                return total
            }
            let ggufFiles = entries.filter { $0.pathExtension.lowercased() == "gguf" }
            if !ggufFiles.isEmpty {
                var total: Int64 = 0
                for file in ggufFiles {
                    guard
                        let values = try? file.resolvingSymlinksInPath().resourceValues(
                            forKeys: [.isRegularFileKey, .fileSizeKey]),
                        values.isRegularFile == true, let size = values.fileSize, size > 0
                    else { return nil }
                    let sum = total.addingReportingOverflow(Int64(size))
                    guard !sum.overflow else { return nil }
                    total = sum.partialValue
                }
                return total
            }
        }
        // Advertised payload size remains useful for a not-yet-installed index-only bundle.
        for name in ["model.safetensors.index.json", "pytorch_model.safetensors.index.json"] {
            let url = root.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                let size = attrs[.size] as? NSNumber, size.int64Value > 0, size.int64Value <= 16 << 20,
                let data = try? Data(contentsOf: url),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let metadata = object["metadata"] as? [String: Any]
            else { continue }
            let total =
                (metadata["total_size"] as? NSNumber)?.int64Value
                ?? (metadata["total_size"] as? String).flatMap(Int64.init)
            if let total, total > 0 { return total }
        }
        if LocalRuntimeBackends.isTrexLinked,
            let inspector = LocalRuntimeBackends.trexBundleInspector,
            let inspection = try? inspector.inspect(directory: root),
            inspection.totalWeightBytes > 0
        {
            return Int64(clamping: inspection.totalWeightBytes)
        }
        return nil
    }

    func withWeightSize(_ bytes: Int64?) -> MLXModel {
        guard let bytes, bytes > 0 else { return self }
        return MLXModel(
            id: id,
            name: name,
            description: description,
            downloadURL: downloadURL,
            isTopSuggestion: isTopSuggestion,
            downloadSizeBytes: downloadSizeBytes,
            weightSizeBytes: bytes,
            ssdResidentBytes: ssdResidentBytes,
            modelType: modelType,
            releasedAt: releasedAt,
            downloads: downloads,
            useCase: useCase,
            rootDirectory: rootDirectory,
            bundleDirectory: bundleDirectory,
            externalSource: externalSource,
            isDecision: catalogIsDecision == true
        )
    }

    /// Match the download manifest's file types, including nested tables and drafters. Metadata only.
    nonisolated static func localBundleDownloadSizeBytes(at directory: URL) -> Int64? {
        let root = directory.resolvingSymlinksInPath()
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            if root.pathExtension.lowercased() == "gguf",
                let values = try? root.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                values.isRegularFile == true, let size = values.fileSize, size > 0
            {
                return Int64(size)
            }
            return nil
        }
        guard
            let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else { return nil }
        var total: Int64 = 0
        var hasTargetWeights = false
        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()
            guard ["json", "jinja", "txt", "model", "safetensors", "gguf"].contains(ext) else {
                continue
            }
            guard
                let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [
                    .isRegularFileKey, .fileSizeKey,
                ]),
                values.isRegularFile == true, let size = values.fileSize
            else { return nil }
            // Enumeration can spell /var as /private/var. Canonicalize the logical parent,
            // not the shard destination: HF cache weight symlinks can point outside the bundle.
            if url.deletingLastPathComponent().resolvingSymlinksInPath().path == root.path,
                (ext == "safetensors" || ext == "gguf"), size > 0 {
                hasTargetWeights = true
            }
            let sum = total.addingReportingOverflow(Int64(size))
            guard !sum.overflow else { return nil }
            total = sum.partialValue
        }
        if hasTargetWeights && total > 0 { return total }
        if LocalRuntimeBackends.isTrexLinked,
            let inspector = LocalRuntimeBackends.trexBundleInspector,
            let inspection = try? inspector.inspect(directory: root),
            inspection.totalWeightBytes > 0
        {
            return Int64(clamping: inspection.totalWeightBytes)
        }
        return nil
    }

    /// Returns a copy carrying the bundle's SSD-resident (n-gram) byte count.
    func withSSDResidentBytes(_ bytes: Int64?) -> MLXModel {
        guard let bytes, bytes >= 0 else { return self }
        return MLXModel(
            id: id,
            name: name,
            description: description,
            downloadURL: downloadURL,
            isTopSuggestion: isTopSuggestion,
            downloadSizeBytes: downloadSizeBytes,
            weightSizeBytes: weightSizeBytes,
            ssdResidentBytes: bytes,
            modelType: modelType,
            releasedAt: releasedAt,
            downloads: downloads,
            useCase: useCase,
            rootDirectory: rootDirectory,
            bundleDirectory: bundleDirectory,
            externalSource: externalSource,
            isDecision: catalogIsDecision == true
        )
    }

    /// Returns a copy with the HF Hub `downloads` count populated. Used to
    /// fold in stats from the OsaurusAI org listing onto curated entries
    /// without rewriting their hand-tuned descriptions / Top Pick flags
    func withDownloads(_ count: Int?) -> MLXModel {
        MLXModel(
            id: id,
            name: name,
            description: description,
            downloadURL: downloadURL,
            isTopSuggestion: isTopSuggestion,
            downloadSizeBytes: downloadSizeBytes,
            weightSizeBytes: weightSizeBytes,
            ssdResidentBytes: ssdResidentBytes,
            modelType: modelType,
            releasedAt: releasedAt,
            downloads: count,
            useCase: useCase,
            rootDirectory: rootDirectory,
            bundleDirectory: bundleDirectory,
            externalSource: externalSource,
            isDecision: catalogIsDecision == true
        )
    }

    /// A jargon-light version of `name` for first-run surfaces (the onboarding
    /// model chooser). The HF-derived `name` carries technical tokens —
    /// instruction-tuned (`it`), quant/precision (`MXFP8`, `MXFP4`, `qat`,
    /// `4bit`, `bf16`, `JANGTQ`, `JANG_4M`), MoE active-params (`A1B`/`A4B`),
    /// and speculative-decode (`MTP`) — which make the title read like a
    /// filename. Stripping them yields a product-style title ("Gemma 4 12B").
    /// The dropped precision is re-surfaced as a separate chip in the chooser so
    /// same-size variants stay distinguishable. Falls back to `name` when
    /// stripping would leave nothing.
    /// Memoized `simplifiedName` results, keyed by the raw `name`.
    ///
    /// The computation is a pure function of `name`, but it runs up to five
    /// `range(of:options:.regularExpression)` probes per token, and that API
    /// recompiles its pattern on every call. Model grids and the chat empty
    /// state read `simplifiedName` per card per SwiftUI update, so the
    /// aggregate regex compilation showed up in the hang reports. Names come
    /// from a curated catalog, so the cache stays small. Same staleness
    /// characteristics as `formattedSizeCache` below: a given `name` always
    /// simplifies to the same string.
    private static let simplifiedNameCache = OSAllocatedUnfairLock<[String: String]>(
        initialState: [:])

    var simplifiedName: String {
        if let hit = Self.simplifiedNameCache.withLock({ $0[name] }) { return hit }
        let computed = computeSimplifiedName()
        Self.simplifiedNameCache.withLock { $0[name] = computed }
        return computed
    }

    private func computeSimplifiedName() -> String {
        func isJargon(_ token: String) -> Bool {
            let t = token.lowercased()
            if t == "it" || t == "qat" || t == "mtp" { return true }
            // Precision / quantization tokens.
            if t.range(of: #"^mxfp\d+$"#, options: .regularExpression) != nil { return true }
            if t.range(of: #"^\d+-?bit$"#, options: .regularExpression) != nil { return true }
            if t == "ternary" || t == "jang" { return true }
            if t == "fp16" || t == "bf16" || t == "fp32" { return true }
            if t.range(of: #"^jangtq\d*$"#, options: .regularExpression) != nil { return true }
            if t.range(of: #"^jang_?\d+[a-z]?$"#, options: .regularExpression) != nil { return true }
            // MoE active-parameter token (e.g. "A1B", "A4B", "A3B").
            if t.range(of: #"^a\d+b$"#, options: .regularExpression) != nil { return true }
            return false
        }
        let kept = name.split(separator: " ").map(String.init).filter { !isJargon($0) }
        let result = kept.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? name : result
    }

    /// Memoized byte-count strings keyed by size. `ByteCountFormatStyle.format`
    /// walks ICU/attributed-string machinery on every call, and the model grid
    /// reads `formattedDownloadSize` for every card on every SwiftUI update —
    /// enough aggregate work to trip the app-hang watchdog on slow machines
    /// (Sentry APPLE-MACOS-VM). Sizes come from a small curated catalog, so
    /// the cache stays tiny. Stale only if the system locale changes
    /// mid-session, which the rest of the formatted UI doesn't survive either.
    private static let formattedSizeCache = OSAllocatedUnfairLock<[Int64: String]>(initialState: [:])

    /// Formatted download size string (e.g., "3.9 GB").
    var formattedDownloadSize: String? {
        guard let bytes = totalSizeEstimateBytes else { return nil }
        return Self.formattedFileSize(bytes)
    }

    /// One decimal-byte formatter for downloads, target weight files and the SSD share of a download.
    static func formattedFileSize(_ bytes: Int64) -> String {
        Self.formattedSizeCache.withLock { cache in
            if let cached = cache[bytes] { return cached }
            let formatted = bytes.formatted(.byteCount(style: .file, allowedUnits: [.gb, .mb]))
            cache[bytes] = formatted
            return formatted
        }
    }

    /// Abbreviated HF Hub download (popularity) count for the card footer
    /// (e.g. 1_234_567 -> "1.2M", 12_345 -> "12.3K", 842 -> "842"). Nil when
    /// the count is unknown or zero so the footer can omit it.
    var formattedDownloads: String? {
        guard let downloads, downloads > 0 else { return nil }
        func abbreviate(_ value: Double, _ suffix: String) -> String {
            let rendered = String(format: "%.1f", value)
            let trimmed = rendered.hasSuffix(".0") ? String(rendered.dropLast(2)) : rendered
            return trimmed + suffix
        }
        switch downloads {
        case 1_000_000...:
            return abbreviate(Double(downloads) / 1_000_000, "M")
        case 1_000...:
            return abbreviate(Double(downloads) / 1_000, "K")
        default:
            return "\(downloads)"
        }
    }

    /// Best estimate of the total model size in bytes.
    /// Uses explicit downloadSizeBytes if available, otherwise estimates based on parameters/quantization.
    var totalSizeEstimateBytes: Int64? {
        if let bytes = downloadSizeBytes, bytes > 0 { return bytes }

        // Estimate based on params and quantization (without the runtime overhead multiplier)
        if let params = parameterCountBillions, let bytesPerParameter {
            let bytes = params * bytesPerParameter * 1_000_000_000
            guard bytes.isFinite, bytes > 0, bytes <= Double(Int64.max) else { return nil }
            return Int64(bytes.rounded(.up))
        }

        return nil
    }

    /// Whether the size is an authoritative Hub/local measurement or a
    /// temporary name-derived fallback.
    var sizeEstimateSource: ModelSizeEstimateSource? {
        if let bytes = downloadSizeBytes, bytes > 0 { return .measured }
        return totalSizeEstimateBytes == nil ? nil : .metadataFallback
    }

    /// Local directory where this model should be stored.
    /// Resolves against the current effective models directory unless an
    /// explicit `rootDirectory` was provided at init (e.g. in tests).
    var localDirectory: URL {
        // Externally-discovered bundles live at an arbitrary absolute path
        // that doesn't follow the `<root>/<org>/<repo>` layout, so return it
        // verbatim.
        if let bundleDirectory { return bundleDirectory }
        let baseDir = rootDirectory ?? DirectoryPickerService.effectiveModelsDirectory()
        let components = id.split(separator: "/").map(String.init)
        return components.reduce(baseDir) { partial, component in
            partial.appendingPathComponent(component, isDirectory: true)
        }
    }

    /// Check if model is downloaded
    /// A model is considered complete if:
    /// - Core config exists: config.json
    /// - Tokenizer assets exist in ANY of the supported variants:
    ///   - tokenizer.json (HF consolidated JSON)
    ///   - BPE: merges.txt + (vocab.json OR vocab.txt)
    ///   - SentencePiece: tokenizer.model OR spiece.model
    /// - At least one *.safetensors file exists (weights)
    ///
    /// Production callers (rootDirectory == nil) hit a process-wide cache
    /// keyed by model id. The cache is invalidated whenever a download
    /// completes or a model is deleted (both already post
    /// `.localModelsChanged`). Tests with an explicit `rootDirectory`
    /// always bypass the cache so the on-disk fixture is consulted.
    /// Without this cache, every SwiftUI body that asked
    /// `filter { $0.isDownloaded }` over the model list paid for 1 + N
    /// `FileManager.fileExists` calls plus an enumerator open per model
    /// — the dominant cost of the Models tab badge and grid recomputes.
    var isDownloaded: Bool {
        let key = downloadCacheKey
        if let cached = MLXModelDownloadCache.value(for: key) { return cached }
        let value = computeIsDownloadedFromDisk()
        MLXModelDownloadCache.set(value, for: key)
        return value
    }

    /// Cache key for the on-disk probes.
    ///
    /// Pinned (`rootDirectory`) and external (`bundleDirectory`) bundles used
    /// to skip the cache entirely, so that a same-id Osaurus entry could not
    /// shadow their on-disk state. The cost was that every read of
    /// `isDownloaded` for those models re-enumerated the bundle directory —
    /// from SwiftUI body getters, on the main thread, which is what put this
    /// probe in the hang reports for users with external model folders.
    ///
    /// Keying those bundles by their absolute directory instead keeps them
    /// from colliding with anything (a path identifies exactly one bundle)
    /// while letting them share the cache. Osaurus-managed models keep the
    /// plain id as their key, so their entries are unchanged.
    var downloadCacheKey: String {
        if rootDirectory == nil && bundleDirectory == nil { return id }
        return "dir:\(localDirectory.path)"
    }

    /// Direct disk check used by `isDownloaded`. Kept exposed so callers
    /// that need a freshness guarantee (e.g. immediately after a manual
    /// file mutation) can bypass the cache.
    func computeIsDownloadedFromDisk() -> Bool {
        let directory = localDirectory
        let fm = FileManager.default
        let resolved = directory.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            return false
        }
        if !isDir.boolValue {
            guard LocalRuntimeBackends.isTrexLinked,
                resolved.pathExtension.lowercased() == "gguf",
                let inspector = LocalRuntimeBackends.trexBundleInspector
            else { return false }
            return inspector.canLoad(directory: resolved)
        }

        // Enumerate the bundle directory once and test membership against the
        // resulting set, rather than issuing a `fileExists` probe per
        // candidate filename. The previous approach could fire well over 250
        // `lstat` syscalls on a cache miss — the sharded-weights check alone
        // probed shard counts 2...256 — and `isDownloaded` is read straight
        // from SwiftUI body getters, enough to trip the main-thread hang
        // watchdog on a cold or slow disk.
        if let names = try? fm.contentsOfDirectory(atPath: resolved.path) {
            let entries = Set(names)

            if entries.contains("config.json") {
                let hasTokenizerJSON = entries.contains("tokenizer.json")
                let hasBPE =
                    entries.contains("merges.txt")
                    && (entries.contains("vocab.json") || entries.contains("vocab.txt"))
                let hasSentencePiece =
                    entries.contains("tokenizer.model") || entries.contains("spiece.model")
                if hasTokenizerJSON || hasBPE || hasSentencePiece {
                    let directWeightSentinels: Set<String> = [
                        "model.safetensors",
                        "weights.safetensors",
                        "model-00001-of-00001.safetensors",
                        "weights-00001-of-00001.safetensors",
                    ]
                    if !entries.isDisjoint(with: directWeightSentinels)
                        || entries.contains("model.safetensors.index.json")
                        || entries.contains("pytorch_model.safetensors.index.json")
                        || entries.contains(where: { name in
                            name.hasPrefix("model-00001-of-") && name.hasSuffix(".safetensors")
                        })
                    {
                        return true
                    }
                }
            }
        }

        if LocalRuntimeBackends.isTrexLinked,
            let inspector = LocalRuntimeBackends.trexBundleInspector,
            inspector.canLoad(directory: resolved)
        {
            return true
        }
        return false
    }

    /// Approximate download timestamp based on directory creation/modification time
    /// Newer downloads should have more recent dates.
    ///
    /// Hits the same id-keyed process cache as `isDownloaded` (invalidated on
    /// `.localModelsChanged`). Read straight from SwiftUI body getters, the
    /// underlying `resourceValues` stat is enough to trip the main-thread hang
    /// watchdog on a cold or slow disk when the Models grid renders many rows.
    var downloadedAt: Date? {
        // Keyed by `downloadCacheKey`, so pinned and external bundles are
        // cached under their directory instead of skipping the cache and
        // re-stating the bundle on every read — mirrors `isDownloaded`.
        let key = downloadCacheKey
        let cached = MLXModelDownloadCache.cachedDate(for: key)
        if cached.hit { return cached.value }
        let value = computeDownloadedAtFromDisk()
        MLXModelDownloadCache.setDate(value, for: key)
        return value
    }

    /// Direct disk stat used by `downloadedAt`. Exposed so callers needing a
    /// freshness guarantee can bypass the cache.
    func computeDownloadedAtFromDisk() -> Date? {
        let directory = localDirectory
        let values = try? directory.resourceValues(forKeys: [
            .creationDateKey, .contentModificationDateKey,
        ])
        return values?.creationDate ?? values?.contentModificationDate
    }

    // MARK: - Metadata Extraction

    var parameterCount: String? { ModelMetadataParser.parameterCount(from: id) }
    var quantization: String? {
        if let parsed = ModelMetadataParser.quantization(from: id) {
            return parsed
        }
        guard isDownloaded else { return nil }
        return BundleQuantizationDetection.quantization(at: localDirectory)
    }

    /// Whether this model supports vision/multimodal input.
    /// For downloaded models, checks vision_config in config.json.
    /// For undownloaded models, checks modelType against VLMTypeRegistry.
    var isVLM: Bool {
        // Memoize: the `isDownloaded` branch below reads `config.json` off
        // disk, which trips the main-thread hang watchdog when the grid
        // evaluates this per row. Keyed by `downloadCacheKey` so pinned and
        // external bundles are cached too, matching `isDownloaded`.
        let key = downloadCacheKey
        if let cached = MLXModelDownloadCache.cachedVLM(for: key) { return cached }
        let value = computeIsVLM()
        MLXModelDownloadCache.setVLM(value, for: key)
        return value
    }

    /// Whether this bundle's checkpoint actually carries audio tensors.
    ///
    /// The composer used to decide audio purely from the model NAME, via
    /// `ModelMediaCapabilities.from(modelId:)`. The checkpoint-fact-driven
    /// answer already existed in `from(directory:modelId:)`, which scans the
    /// safetensors index for `embed_audio.embedding_projection` — nothing on
    /// the composer path reached it. Live result: gemma-4 E2B-it-8bit, which
    /// does carry that tensor, offered "Select files to attach (image
    /// supported)" and greyed every `.wav` out, so an audio-capable model
    /// could not be given audio at all.
    ///
    /// Memoized like `isVLM` because the probe reads the index off disk and
    /// the composer asks from a SwiftUI body getter.
    var hasAudioTensors: Bool {
        let key = downloadCacheKey
        if let cached = MLXModelDownloadCache.cachedAudio(for: key) { return cached }
        var value = false
        if isDownloaded {
            value = ModelMediaCapabilities.bundleCarriesAudio(directory: localDirectory, modelId: id)
            if !value,
                !FileManager.default.fileExists(
                    atPath: localDirectory.appendingPathComponent("config.json").path),
                LocalRuntimeBackends.isTrexLinked,
                let inspector = LocalRuntimeBackends.trexBundleInspector,
                let inspection = try? inspector.inspect(directory: localDirectory)
            {
                value = inspection.modalities.audio
            }
        }
        MLXModelDownloadCache.setAudio(value, for: key)
        return value
    }

    var mediaCapabilities: ModelMediaCapabilities.Capabilities {
        ModelMediaCapabilities.from(directory: localDirectory, modelId: id)
    }

    /// Never reads the bundle on the calling thread. nil while the evidence
    /// is loading; `LocalVisionEvidence.evidenceReady` fires when it lands.
    var mediaCapabilitiesSnapshot: ModelMediaCapabilities.Capabilities? {
        ModelMediaCapabilities.cachedFrom(directory: localDirectory, modelId: id)
    }

    /// Direct (uncached) VLM detection used by `isVLM`.
    func computeIsVLM() -> Bool {
        if isDownloaded {
            if VLMDetection.isVLM(at: localDirectory, modelId: id) {
                return true
            }
            if !FileManager.default.fileExists(
                atPath: localDirectory.appendingPathComponent("config.json").path),
                LocalRuntimeBackends.isTrexLinked,
                let inspector = LocalRuntimeBackends.trexBundleInspector,
                let inspection = try? inspector.inspect(directory: localDirectory)
            {
                return inspection.modalities.vision
            }
            return false
        }
        if let mt = modelType { return VLMDetection.isVLM(modelType: mt) }
        return VLMDetection.isVLM(modelId: id)
    }

    /// Whether the on-disk bundle is loadable by the active local engine (MLX
    /// on vMLX; GGUF/EXL3/NVFP4/MXFP4/8/JANG*/MLX via `TrexBundleInspector`
    /// when TREX is linked and selected). Catalog entries that aren't on disk
    /// yet return `true` — they're curated builds and there's nothing to
    /// inspect; the check only matters for downloaded/external bundles
    /// co-mingled in a shared model store. Verdict is cached per directory and
    /// engine by `ModelFormatDetection` (dropped on `.localModelsChanged` and
    /// backend changes), so reading it per row stays cheap.
    var isMLXFormat: Bool {
        guard isDownloaded else { return true }
        return ModelFormatDetection.isMLXFormat(at: localDirectory, modelId: id)
    }

    /// A non-generative decision task declared by the publisher or local bundle.
    /// Keep it out of chat selectors before, during and after downloading.
    /// Runtime decision admission still validates the actual installed bundle.
    var isDecision: Bool { catalogIsDecision == true || DecisionDetection.isDecision(at: localDirectory) }

    var isEmbedding: Bool {
        EmbeddingModelCatalog.isCatalogId(id) || EmbeddingDetection.isEmbedding(at: localDirectory)
    }

    /// Memoizes `family` per model name. The model grid derives card gradients
    /// from `family` for every card on every SwiftUI update, and each
    /// computation lowercases and scans the name against the whole match
    /// table — enough aggregate work to trip the app-hang watchdog on slow
    /// machines. Names come from a small curated catalog, so the cache stays
    /// tiny.
    private static let familyCache = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    /// Extracts the model family from the name/id (e.g., "Llama", "Qwen", "Gemma", "Phi")
    var family: String {
        Self.familyCache.withLock { cache in
            if let cached = cache[self.name] { return cached }
            let computed = computeFamily()
            cache[self.name] = computed
            return computed
        }
    }

    private func computeFamily() -> String {
        let name = self.name.lowercased()

        // 1. Check for common families first (strong matches)
        let strongMatches = [
            "llama": "Llama",
            "qwen": "Qwen",
            "gemma": "Gemma",
            "phi": "Phi",
            "mistral": "Mistral",
            "mixtral": "Mixtral",
            "deepseek": "DeepSeek",
            "nemotron": "Nemotron",
            "command-r": "Command-R",
            "grok": "Grok",
            "yi": "Yi",
            "falcon": "Falcon",
            "internlm": "InternLM",
            "stablelm": "StableLM",
            "smollm": "SmolLM",
            "hermes": "Hermes",
            "liquid": "Liquid",
            "lfm": "Liquid",
            "starcoder": "StarCoder",
            "granite": "Granite",
            "exat": "Exat",
            "opcoder": "OpCoder",
            "opencoder": "OpenCoder",
        ]

        for (key, value) in strongMatches {
            if name.contains(key) { return value }
        }

        // 2. Fallback heuristic: clean up the name and take the first part
        // Remove common vendor prefixes
        var cleaned = self.name
        let prefixes = [
            "Meta-", "Google-", "Mistral-", "MistralAI-", "Microsoft-", "NousResearch-", "Qwen-", "DeepSeek-",
        ]
        for prefix in prefixes {
            if cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                break
            }
        }

        // Take first semantic part (before dash or dot)
        let parts = cleaned.components(separatedBy: CharacterSet(charactersIn: "-. "))
        if let first = parts.first, !first.isEmpty {
            // Filter out junk or purely numeric parts
            if first.rangeOfCharacter(from: .letters) != nil {
                return first.capitalized
            }
        }

        return "Other"
    }

    // MARK: - Memory Estimation & Hardware Compatibility

    private static let bytesPerGB: Double = 1024 * 1024 * 1024

    /// Numeric parameter count in billions (e.g. "7B" -> 7.0, "270M" -> 0.27)
    var parameterCountBillions: Double? {
        ModelMetadataParser.parameterCountBillions(from: id)
    }

    /// Bytes per parameter based on the quantization extracted from the model name.
    private var bytesPerParameter: Double? {
        // Mixed packed formats and SSD tables cannot be sized from a marketing precision label.
        // Wait for the measured Hub/local inventory rather than present an invented 4-bit estimate.
        if id.range(of: #"(?i)(^|[-/])jang(?:h|ht|tq|[_0-9]|$)"#, options: .regularExpression) != nil,
            quantization == nil || quantization?.uppercased().hasPrefix("JANG") == true
        {
            return nil
        }
        guard let quant = quantization?.lowercased() else { return 0.5 }

        // MXFP / NVFP4 / FP8 precision formats encode the bit-width in the suffix and
        // don't carry an "N-bit" substring. MXFP8 / FP8 are 8-bit-class formats
        // (~1.0 byte/param); MXFP4 / NVFP4 are 4-bit-class (~0.5 byte/param).
        if quant.contains("mxfp8") || quant.contains("fp8") { return 1.0 }
        if quant.contains("mxfp4") || quant.contains("nvfp4") { return 0.5 }
        if quant == "ternary" { return 0.25 }

        // EXL3 / bpw labels carry bits-per-weight (e.g. "exl3 4.0bpw", "4.25bpw").
        if quant.contains("exl3") || quant.contains("bpw") {
            if let range = quant.range(of: #"\d+(?:\.\d+)?(?=\s*bpw)"#, options: .regularExpression),
                let bpw = Double(quant[range]), bpw > 0
            {
                return bpw / 8.0
            }
            return 0.5
        }

        // GGUF quantization labels (`q2_k`, `q3_k`, `q4_k_m`, `q5_k_m`, `q6_k`,
        // `q8_0`, `iq4_xs`, etc.).
        if quant.hasPrefix("iq1") { return 0.25 }
        if quant.hasPrefix("q2_") || quant.hasPrefix("iq2") { return 0.3125 }
        if quant.hasPrefix("q3_") || quant.hasPrefix("iq3") { return 0.4375 }
        if quant.hasPrefix("iq4") || quant.hasPrefix("q4_0") || quant.hasPrefix("q4_1") { return 0.5 }
        if quant.hasPrefix("q4_k") { return 0.5625 }
        if quant.hasPrefix("q5_") { return 0.6875 }
        if quant.hasPrefix("q6_k") || quant.hasPrefix("q6_") { return 0.8125 }
        if quant.hasPrefix("q8_") { return 1.0 }

        let bitWidths: [(String, Double)] = [
            ("1-bit", 0.125), ("2-bit", 0.25), ("3-bit", 0.375), ("4-bit", 0.5),
            ("5-bit", 0.625), ("6-bit", 0.75), ("8-bit", 1.0),
        ]
        for (label, bytes) in bitWidths {
            if quant.contains(label) { return bytes }
        }

        switch quant {
        case "fp16", "bf16": return 2.0
        case "fp32": return 4.0
        default: return 0.5
        }
    }

    /// Estimated baseline memory required to run this model (in GB), including
    /// ordinary chat activations and runtime buffers.
    ///
    /// Prefers the **measured** on-disk size (folded in from `ModelSizeCache`
    /// via `withDownloadSize`) when known — weights dominate the footprint, so
    /// the real byte count plus the headroom multiplier is more honest than
    /// the `params × bytesPerParameter` constant heuristic. The heuristic is
    /// only the fallback for entries we haven't sized yet.
    var estimatedMemoryGB: Double? {
        guard let bytes = residentWeightEstimateBytes else { return nil }
        return GPUMemoryBudget.estimatedChatWorkingSetBytes(onDiskBytes: bytes)
            .map { Double($0) / Self.bytesPerGB }
    }

    /// Formatted estimated running-memory value (e.g. "3.5 GB"). Call sites
    /// label it as estimated instead of embedding an approximation marker,
    /// which avoids constructions such as "~~3.5 GB".
    var formattedEstimatedMemory: String? {
        guard let gb = estimatedMemoryGB else { return nil }
        return gb < 1.0
            ? String(format: "%.0f MB", gb * 1024)
            : String(format: "%.1f GB", gb)
    }

    /// Complete fit calculation used by every model-selection surface.
    /// Weights that must be resident to run: the download minus SSD-resident tables.
    var residentWeightEstimateBytes: Int64? {
        guard let total = weightSizeBytes ?? totalSizeEstimateBytes else { return nil }
        guard weightSizeBytes != nil || sizeEstimateSource == .measured, let ssd = ssdResidentBytes, ssd > 0,
            ssd < total
        else { return total }
        return total - ssd
    }

    func memoryAssessment(totalMemoryGB: Double) -> ModelMemoryAssessment {
        GPUMemoryBudget.assessment(
            modelSizeBytes: residentWeightEstimateBytes,
            sizeSource: sizeEstimateSource,
            physicalMemoryGB: totalMemoryGB
        )
    }

    /// Assess whether this model can run on a Mac with `totalMemoryGB` of
    /// unified memory.
    ///
    /// Sized against `GPUMemoryBudget`, not raw RAM. MLX loads weights into
    /// Metal buffers and macOS silently pages anything past the GPU working
    /// set, so a model measured against `physicalMemory` can look like it has
    /// headroom to spare, load without a single error, and then decode at a
    /// character every few seconds. A 35B MXFP8 bundle needs ~42 GB and a
    /// 48 GB Mac budgets only ~36 GB to the GPU: 89% of RAM, but 119% of what
    /// it can actually hold.
    func compatibility(totalMemoryGB: Double) -> ModelCompatibility {
        memoryAssessment(totalMemoryGB: totalMemoryGB).compatibility
    }

    /// Compact month-and-year form of `releasedAt`, e.g. "Apr 2026" in English
    /// and "2026年4月" in Chinese. The localized prefix ("Released …") lives at
    /// the call site, so this half has to follow the same locale or the two
    /// halves disagree.
    var formattedReleaseMonth: String? {
        guard let date = releasedAt else { return nil }
        return MLXModel.releaseMonthFormatter.string(from: date)
    }

    /// Localized template so month name, order and separators follow the locale.
    /// Mirrors `NativeMessageCellView.timestampFormatter`.
    private static let releaseMonthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMyyyy")
        return f
    }()
}

/// Hardware compatibility assessment for a model.
enum ModelCompatibility {
    case compatible
    case tight
    case tooLarge
    case unknown

    /// Shared plain-language verdict used anywhere a user chooses a model.
    var displayName: String {
        switch self {
        case .compatible: return LCached("Runs well")
        case .tight: return LCached("Memory may be tight")
        case .tooLarge: return LCached("Not recommended")
        case .unknown: return LCached("Not enough information")
        }
    }
}

// MARK: - Use Case

/// Editorial category for the colored "use case" pill so users can scan
/// the curated catalog by intent rather than decoding model ids. Set on
/// curated entries only; HF auto-discovered entries leave it `nil`.
enum ModelUseCase: String, Codable, CaseIterable {
    /// Daily chat / writing — the everyday default.
    case general
    /// Multimodal (images, video, audio) — the VLM family.
    case vision
    /// Chain-of-thought / agentic — Nemotron-3 et al.
    case reasoning
    /// Agentic-coding tuned (Laguna).
    case coding
    /// Sub-~6 GB — runs on base-RAM Macs.
    case smallest
    /// Premium tier — top of the catalog, needs 64 GB+ unified memory.
    case bestQuality

    /// Localized label rendered inside the badge chip.
    var displayName: String {
        switch self {
        case .general: return L("General")
        case .vision: return L("Vision")
        case .reasoning: return L("Reasoning")
        case .coding: return L("Coding")
        case .smallest: return L("Runs Anywhere")
        case .bestQuality: return L("Best Quality")
        }
    }

    /// SF Symbol used as the leading icon on the badge.
    var iconName: String {
        switch self {
        case .general: return "bubble.left.and.bubble.right.fill"
        case .vision: return "eye.fill"
        case .reasoning: return "brain.head.profile"
        case .coding: return "chevron.left.forwardslash.chevron.right"
        case .smallest: return "leaf.fill"
        case .bestQuality: return "sparkles"
        }
    }

    /// Tint for the badge chrome. Vision reuses the existing VLM purple
    /// so the visual language stays consistent with the model detail
    /// type badge.
    var ink: DataInk {
        switch self {
        case .general: .blue
        case .vision: .purple
        case .reasoning: .orange
        case .coding: .green
        case .smallest: .teal
        case .bestQuality: .indigo
        }
    }
}

/// Download state for tracking progress
enum DownloadState: Equatable {
    case notStarted
    case downloading(progress: Double)
    /// Paused mid-download. The orchestration task has been cancelled, but
    /// the partial bytes on disk are kept and (when supported by the server)
    /// `URLSession`-level resume data is held in memory by the download
    /// service so that `resume(_:)` can pick up from the same byte offset.
    case paused(progress: Double)
    case completed
    case failed(error: String)
}

/// UI-only memoization. Runtime admission always revalidates the actual bundle.
private enum DecisionDetection {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cache: [String: Bool] = [:]
    private nonisolated(unsafe) static var epoch = 0
    private nonisolated(unsafe) static var observed = false

    static func isDecision(at directory: URL) -> Bool {
        let key = directory.path
        lock.lock()
        if !observed {
            observed = true
            NotificationCenter.default.addObserver(forName: .localModelsChanged, object: nil, queue: nil) { _ in
                lock.lock(); epoch += 1; cache.removeAll(keepingCapacity: true); lock.unlock()
            }
        }
        let cached = cache[key], generation = epoch
        lock.unlock()
        if let cached { return cached }
        let result = DecisionBundle.declaresDecisionModel(at: directory)
        lock.lock()
        if epoch == generation { cache[key] = result }
        lock.unlock()
        return result
    }
}

/// On-disk quantization fallback for installed bundles whose folder/repo name
/// omits the quantization token (e.g., an EXL3 folder without `exl3` in its
/// name). Checks `config.json` (`quantization_config.quant_method == "exl3"`)
/// first, then falls back to `TrexBundleInspector`. Memoized per bundle path
/// and invalidated on `.localModelsChanged` / backend switches.
private enum BundleQuantizationDetection {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cache: [String: String?] = [:]
    private nonisolated(unsafe) static var epoch = 0
    private nonisolated(unsafe) static var observed = false

    static func quantization(at directory: URL) -> String? {
        let hasInspector = LocalRuntimeBackends.isTrexLinked && LocalRuntimeBackends.trexBundleInspector != nil
        let key = "\(directory.standardizedFileURL.path)|\(hasInspector)"
        lock.lock()
        if !observed {
            observed = true
            let clear: @Sendable (Notification) -> Void = { _ in
                lock.lock(); epoch += 1; cache.removeAll(keepingCapacity: true); lock.unlock()
            }
            NotificationCenter.default.addObserver(forName: .localModelsChanged, object: nil, queue: nil, using: clear)
            NotificationCenter.default.addObserver(
                forName: LocalRuntimeBackendStore.didChangeNotification, object: nil, queue: nil, using: clear)
        }
        let cached = cache[key]
        let generation = epoch
        lock.unlock()
        if let cached { return cached }

        let result = probe(at: directory)
        lock.lock()
        if epoch == generation { cache[key] = result }
        lock.unlock()
        return result
    }

    private static func probe(at directory: URL) -> String? {
        let configURL = directory.appendingPathComponent("config.json")
        if let data = try? Data(contentsOf: configURL),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let quantConfig = json["quantization_config"] as? [String: Any]
        {
            let method = (quantConfig["quant_method"] as? String)?.lowercased()
            if method == "exl3" || quantConfig["exl3_version"] != nil {
                if let bpw = extractBPW(from: quantConfig) {
                    return "EXL3 \(formatBPW(bpw))bpw"
                }
                return "EXL3"
            }
        }
        if LocalRuntimeBackends.isTrexLinked,
            let inspector = LocalRuntimeBackends.trexBundleInspector,
            let inspection = try? inspector.inspect(directory: directory),
            inspection.format == .exl3
        {
            return "EXL3"
        }
        return nil
    }

    private static func extractBPW(from quantConfig: [String: Any]) -> Double? {
        for key in ["bits", "bpw", "bits_per_weight"] {
            if let num = quantConfig[key] as? NSNumber {
                let value = num.doubleValue
                if value.isFinite, value > 0 { return value }
            }
        }
        return nil
    }

    private static func formatBPW(_ value: Double) -> String {
        let rounded = (value * 1000).rounded() / 1000
        if abs(rounded - rounded.rounded()) < 1e-6 {
            return String(format: "%.1f", rounded)
        }
        var formatted = String(format: "%.3f", rounded)
        while formatted.hasSuffix("0") { formatted.removeLast() }
        if formatted.hasSuffix(".") { formatted.append("0") }
        return formatted
    }
}
