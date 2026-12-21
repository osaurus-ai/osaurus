//
//  EmbeddingProfile.swift
//  osaurus
//
//  The embedding model every semantic index in the process is built with.
//  Resolved once at launch from Model Defaults → Embedding Model; changing
//  the setting takes effect on the next launch, because every Vectura index
//  is opened against one fixed dimension and vector space.
//

import Foundation

/// Which runtime produces the vectors.
public enum EmbeddingBackend: String, Codable, Sendable {
    /// Static token-embedding lookup (Model2Vec / Potion). No transformer pass.
    case model2vec
    /// Encoder or decoder transformer run through MLXEmbedders.
    case transformer
}

/// Whether the text being embedded is a search query, a stored document, or
/// raw API input. Retrieval models trained with asymmetric prompts need the
/// query and document sides prefixed differently; raw input is embedded as-is.
public enum EmbeddingRole: String, Sendable {
    case query
    case document
    case raw

    @TaskLocal public static var current: EmbeddingRole = .raw
}

/// How token states are reduced to one vector, as declared by the bundle's
/// sentence-transformers pooling config.
public enum EmbeddingPooling: String, Codable, Sendable {
    /// The first token's hidden state. Sentence-transformers "cls" pooling
    /// reads the raw `[CLS]` state, not BERT's tanh pooler head.
    case firstToken
    case mean
    case max
    /// The final non-padding token (decoder embedders such as Qwen3-Embedding).
    case lastToken
}

public struct EmbeddingProfile: Equatable, Sendable {
    /// Repository-style id, e.g. `mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ`.
    public let modelId: String
    public let backend: EmbeddingBackend
    public let dimension: Int
    /// `config.json` `model_type`, lowercased. `model2vec` for static models.
    public let modelType: String
    public let pooling: EmbeddingPooling
    public let queryPrefix: String
    public let documentPrefix: String
    /// Tokens kept per input after special tokens are added.
    public let maxSequenceLength: Int
    /// Bundle directory. `nil` only for the built-in model, which resolves
    /// its own bundled weights.
    public let directory: URL?
    /// Sum of the bundle's safetensors files, used for Memory Safety admission.
    public let weightBytes: Int64
    /// First position id. RoBERTa-family encoders number positions from
    /// `pad_token_id + 1`; every other family starts at 0.
    public let positionOffset: Int
    /// Transformer depth and attention heads, which size per-pass batches.
    public let layerCount: Int
    public let headCount: Int
    public let isBuiltIn: Bool

    public init(
        modelId: String,
        backend: EmbeddingBackend,
        dimension: Int,
        modelType: String,
        pooling: EmbeddingPooling,
        queryPrefix: String = "",
        documentPrefix: String = "",
        maxSequenceLength: Int = 512,
        directory: URL?,
        weightBytes: Int64 = 0,
        positionOffset: Int = 0,
        layerCount: Int = 12,
        headCount: Int = 12,
        isBuiltIn: Bool = false
    ) {
        self.modelId = modelId
        self.backend = backend
        self.dimension = dimension
        self.modelType = modelType
        self.pooling = pooling
        self.queryPrefix = queryPrefix
        self.documentPrefix = documentPrefix
        self.maxSequenceLength = maxSequenceLength
        self.directory = directory
        self.weightBytes = weightBytes
        self.positionOffset = positionOffset
        self.layerCount = layerCount
        self.headCount = headCount
        self.isBuiltIn = isBuiltIn
    }

    public static let builtInModelId = "minishlab/potion-base-4M"

    public static let builtIn = EmbeddingProfile(
        modelId: builtInModelId,
        backend: .model2vec,
        dimension: 128,
        modelType: "model2vec",
        pooling: .mean,
        directory: nil,
        isBuiltIn: true
    )

    /// The name clients send and receive in the `model` field of the
    /// embeddings APIs: the repository name without its owner.
    public var apiName: String {
        modelId.split(separator: "/").last.map(String.init) ?? modelId
    }

    /// The Vectura directory each search service stores this profile's index
    /// under. The built-in model keeps the original `vectura` name so
    /// existing installs reuse their index; any other profile gets its own
    /// directory, and switching back never reads vectors of another space.
    public var indexDirectoryName: String {
        isBuiltIn ? "vectura" : "vectura-\(Self.slug(modelId))-\(dimension)"
    }

    public func prefix(for role: EmbeddingRole) -> String {
        switch role {
        case .query: return queryPrefix
        case .document: return documentPrefix
        case .raw: return ""
        }
    }

    public static func isBuiltInId(_ id: String) -> Bool {
        let lowered = id.lowercased()
        return lowered == builtInModelId.lowercased()
            || lowered == builtIn.apiName.lowercased()
    }

    static func slug(_ id: String) -> String {
        var out = ""
        var lastWasDash = false
        for scalar in id.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash {
                out.append("-")
                lastWasDash = true
            }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

public enum EmbeddingProfileError: LocalizedError, Equatable, Sendable {
    case modelNotInstalled(modelId: String)
    case unsupportedModel(modelId: String, reason: String)
    case memoryRefused(modelId: String, field: String, message: String)
    case loadFailed(modelId: String, message: String)

    public var modelId: String {
        switch self {
        case .modelNotInstalled(let id), .unsupportedModel(let id, _),
            .memoryRefused(let id, _, _), .loadFailed(let id, _):
            return id
        }
    }

    public var errorDescription: String? {
        switch self {
        case .modelNotInstalled(let id):
            return
                "The embedding model \(id) is not installed. Download it from Local Models → Embedding, or switch Model Defaults → Embedding Model back to the built-in model."
        case .unsupportedModel(let id, let reason):
            return "The embedding model \(id) can't run in Osaurus: \(reason)"
        case .memoryRefused(let id, let field, let message):
            return "Memory Safety refused to load the embedding model \(id) (\(field)): \(message)"
        case .loadFailed(let id, let message):
            return "The embedding model \(id) failed to load: \(message)"
        }
    }
}

// MARK: - Bundle metadata

/// What an embedding bundle declares about itself on disk.
struct EmbeddingBundleInfo: Equatable, Sendable {
    var modelType: String?
    var architectures: [String]
    var hiddenSize: Int?
    var maxPositionEmbeddings: Int?
    var padTokenId: Int?
    var layerCount: Int?
    var headCount: Int?
    /// Pooling declared by `1_Pooling/config.json`.
    var declaredPooling: EmbeddingPooling?
    /// `config_sentence_transformers.json` `prompts`.
    var prompts: [String: String]
    /// `sentence_bert_config.json` `max_seq_length`.
    var maxSequenceLength: Int?
    var hasVisionConfig: Bool
    var hasSentenceTransformersMarkers: Bool
    var hasTokenizer: Bool
    var weightBytes: Int64

    var hasWeights: Bool { weightBytes > 0 }

    static func isBundleDirectory(_ directory: URL, allowTrexGGUF: Bool) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.appendingPathComponent("config.json").path) {
            return true
        }
        guard allowTrexGGUF else { return false }
        if !ggufFiles(in: directory).isEmpty {
            return true
        }
        return LocalRuntimeBackends.trexBundleInspector?.canLoad(directory: directory) == true
    }

    static func read(at directory: URL, allowTrexInspection: Bool = false) -> EmbeddingBundleInfo? {
        let fm = FileManager.default
        func exists(_ name: String) -> Bool {
            fm.fileExists(atPath: directory.appendingPathComponent(name).path)
        }

        let poolingConfig = jsonObject(directory.appendingPathComponent("1_Pooling/config.json"))
        let stConfig = jsonObject(directory.appendingPathComponent("config_sentence_transformers.json"))
        let sbertConfig = jsonObject(directory.appendingPathComponent("sentence_bert_config.json"))

        var prompts: [String: String] = [:]
        if let raw = stConfig?["prompts"] as? [String: Any] {
            for (key, value) in raw {
                if let value = value as? String { prompts[key] = value }
            }
        }

        let hasStandaloneTokenizer =
            exists("tokenizer.json")
            || exists("tokenizer.model") || exists("spiece.model")
            || (exists("vocab.txt") || exists("vocab.json"))

        if let config = jsonObject(directory.appendingPathComponent("config.json")) {
            let textConfig = config["text_config"] as? [String: Any]
            let safetensorsSize = safetensorsBytes(in: directory)
            let ggufSize = allowTrexInspection ? ggufBytes(in: directory) : 0
            let ggufMeta = (allowTrexInspection && ggufSize > 0) ? readGGUFMetadata(in: directory) : nil
            let inspected = (allowTrexInspection && safetensorsSize == 0)
                ? (try? LocalRuntimeBackends.trexBundleInspector?.inspect(directory: directory))
                : nil

            let resolvedModelType =
                (config["model_type"] as? String)?.lowercased()
                ?? inspected?.modelType?.lowercased()
                ?? ggufMeta?.architecture?.lowercased()
            let resolvedHiddenSize =
                int(config["hidden_size"]) ?? int(config["hidden_dim"]) ?? int(config["d_model"])
                ?? int(textConfig?["hidden_size"]) ?? ggufMeta?.embeddingLength
            let resolvedWeightBytes: Int64 =
                safetensorsSize > 0
                ? safetensorsSize
                : (ggufSize > 0 ? ggufSize : Int64(clamping: inspected?.totalWeightBytes ?? 0))

            return EmbeddingBundleInfo(
                modelType: resolvedModelType,
                architectures: config["architectures"] as? [String] ?? [],
                hiddenSize: resolvedHiddenSize,
                maxPositionEmbeddings: int(config["max_position_embeddings"])
                    ?? int(textConfig?["max_position_embeddings"])
                    ?? inspected?.contextLength
                    ?? ggufMeta?.contextLength,
                padTokenId: int(config["pad_token_id"]) ?? ggufMeta?.padTokenId,
                layerCount: int(config["num_hidden_layers"]) ?? int(config["n_layer"])
                    ?? int(textConfig?["num_hidden_layers"]) ?? ggufMeta?.layerCount,
                headCount: int(config["num_attention_heads"]) ?? int(config["n_head"])
                    ?? int(textConfig?["num_attention_heads"]) ?? ggufMeta?.headCount,
                declaredPooling: poolingConfig.flatMap(pooling(from:)) ?? ggufMeta?.pooling,
                prompts: prompts,
                maxSequenceLength: int(sbertConfig?["max_seq_length"]),
                hasVisionConfig: config["vision_config"] != nil,
                hasSentenceTransformersMarkers: exists("modules.json") || poolingConfig != nil || stConfig != nil,
                hasTokenizer: hasStandaloneTokenizer || ggufSize > 0,
                weightBytes: resolvedWeightBytes
            )
        }

        // GGUF or TREX-inspectable embedding bundle without config.json.
        guard allowTrexInspection else { return nil }
        let ggufSize = ggufBytes(in: directory)
        let inspector = LocalRuntimeBackends.trexBundleInspector
        let inspected = try? inspector?.inspect(directory: directory)
        let canLoad = (inspected?.supportedEngines.contains(.trex) == true)
            || (inspector?.canLoad(directory: directory) == true)
        guard ggufSize > 0 || canLoad else { return nil }

        let ggufMeta = ggufSize > 0 ? readGGUFMetadata(in: directory) : nil
        let resolvedModelType = (inspected?.modelType ?? ggufMeta?.architecture)?.lowercased()
        let resolvedWeightBytes: Int64 =
            ggufSize > 0 ? ggufSize : Int64(clamping: inspected?.totalWeightBytes ?? 0)

        return EmbeddingBundleInfo(
            modelType: resolvedModelType,
            architectures: [],
            hiddenSize: ggufMeta?.embeddingLength,
            maxPositionEmbeddings: inspected?.contextLength ?? ggufMeta?.contextLength,
            padTokenId: ggufMeta?.padTokenId,
            layerCount: ggufMeta?.layerCount,
            headCount: ggufMeta?.headCount,
            declaredPooling: poolingConfig.flatMap(pooling(from:)) ?? ggufMeta?.pooling,
            prompts: prompts,
            maxSequenceLength: int(sbertConfig?["max_seq_length"]),
            hasVisionConfig: inspected?.modalities.vision ?? false,
            hasSentenceTransformersMarkers: exists("modules.json") || poolingConfig != nil || stConfig != nil,
            hasTokenizer: hasStandaloneTokenizer || ggufSize > 0,
            weightBytes: resolvedWeightBytes
        )
    }

    /// Sentence-transformers pooling flags. Order matches its own precedence
    /// when more than one flag is set.
    static func pooling(from config: [String: Any]) -> EmbeddingPooling? {
        if let mode = config["pooling_mode"] as? String {
            switch mode.lowercased() {
            case "cls": return .firstToken
            case "mean": return .mean
            case "max": return .max
            case "lasttoken": return .lastToken
            default: break
            }
        }
        if config["pooling_mode_cls_token"] as? Bool == true { return .firstToken }
        if config["pooling_mode_max_tokens"] as? Bool == true { return .max }
        if config["pooling_mode_mean_tokens"] as? Bool == true { return .mean }
        if config["pooling_mode_lasttoken"] as? Bool == true { return .lastToken }
        return nil
    }

    private static func jsonObject(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? Double { return Int(value) }
        return nil
    }

    private static func safetensorsBytes(in directory: URL) -> Int64 {
        let fm = FileManager.default
        guard
            let entries = try? fm.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
        else { return 0 }
        return entries.reduce(Int64(0)) { total, url in
            guard url.pathExtension == "safetensors" else { return total }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
    }

    private static func ggufFiles(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard
            let entries = try? fm.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
        else { return [] }
        return entries
            .filter { $0.pathExtension.lowercased() == "gguf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func ggufBytes(in directory: URL) -> Int64 {
        ggufFiles(in: directory).reduce(Int64(0)) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
    }

    private struct GGUFMetadata {
        var architecture: String?
        var embeddingLength: Int?
        var contextLength: Int?
        var layerCount: Int?
        var headCount: Int?
        var padTokenId: Int?
        var pooling: EmbeddingPooling?
    }

    /// Reads essential embedding metadata (`general.architecture`,
    /// `<arch>.embedding_length`, `<arch>.context_length`, `<arch>.block_count`,
    /// `<arch>.attention.head_count`, `<arch>.pooling_type`) directly from the
    /// first `.gguf` header without loading tensor payloads.
    private static func readGGUFMetadata(in directory: URL) -> GGUFMetadata? {
        guard let url = ggufFiles(in: directory).first,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize >= 24 else { return nil }
        try? handle.seek(toOffset: 0)

        func readExact(_ count: Int) -> Data? {
            guard count >= 0, let data = try? handle.read(upToCount: count), data.count == count else {
                return nil
            }
            return data
        }

        func readU32() -> UInt32? {
            guard let data = readExact(4) else { return nil }
            return data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        }

        func readU64() -> UInt64? {
            guard let data = readExact(8) else { return nil }
            return data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
        }

        func readString(maxLength: Int = 1_048_576) -> String? {
            guard let rawLen = readU64(), rawLen <= UInt64(maxLength) else { return nil }
            let len = Int(rawLen)
            if len == 0 { return "" }
            guard let data = readExact(len) else { return nil }
            return String(data: data, encoding: .utf8)
        }

        func skipBytes(_ count: UInt64) -> Bool {
            guard let current = try? handle.offset() else { return false }
            let (next, overflow) = current.addingReportingOverflow(count)
            guard !overflow, next <= fileSize else { return false }
            return (try? handle.seek(toOffset: next)) != nil
        }

        func fixedWidth(for valueType: UInt32) -> UInt64? {
            switch valueType {
            case 0, 1, 7: return 1  // UINT8, INT8, BOOL
            case 2, 3: return 2     // UINT16, INT16
            case 4, 5, 6: return 4  // UINT32, INT32, FLOAT32
            case 10, 11, 12: return 8  // UINT64, INT64, FLOAT64
            default: return nil
            }
        }

        func skipValue(type: UInt32, depth: Int = 0) -> Bool {
            guard depth < 8 else { return false }
            if let width = fixedWidth(for: type) {
                return skipBytes(width)
            }
            switch type {
            case 8:  // STRING
                guard let len = readU64() else { return false }
                return skipBytes(len)
            case 9:  // ARRAY
                guard let elemType = readU32(), let count = readU64() else { return false }
                if let elemWidth = fixedWidth(for: elemType) {
                    let (bytes, overflow) = count.multipliedReportingOverflow(by: elemWidth)
                    guard !overflow else { return false }
                    return skipBytes(bytes)
                }
                guard count <= 2_000_000 else { return false }
                for _ in 0 ..< count {
                    if !skipValue(type: elemType, depth: depth + 1) { return false }
                }
                return true
            default:
                return false
            }
        }

        func readIntValue(type: UInt32) -> Int? {
            switch type {
            case 0: return readExact(1).map { Int($0[0]) }
            case 1: return readExact(1).map { Int(Int8(bitPattern: $0[0])) }
            case 2: return readExact(2).map { Int($0.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).littleEndian }) }
            case 3: return readExact(2).map { Int($0.withUnsafeBytes { $0.loadUnaligned(as: Int16.self).littleEndian }) }
            case 4: return readU32().map { Int($0) }
            case 5: return readExact(4).map { Int($0.withUnsafeBytes { $0.loadUnaligned(as: Int32.self).littleEndian }) }
            case 10: return readU64().flatMap { Int(exactly: $0) }
            case 11: return readExact(8).map { Int($0.withUnsafeBytes { $0.loadUnaligned(as: Int64.self).littleEndian }) }
            default: return nil
            }
        }

        guard let magic = readExact(4), String(data: magic, encoding: .ascii) == "GGUF" else {
            return nil
        }
        guard let version = readU32(), (2 ... 3).contains(version) else { return nil }
        guard readU64() != nil, let kvCount = readU64(), kvCount <= 65_536 else { return nil }

        var meta = GGUFMetadata()
        for _ in 0 ..< kvCount {
            guard let key = readString(maxLength: 4096), let valueType = readU32() else { break }
            if key == "general.architecture", valueType == 8 {
                meta.architecture = readString(maxLength: 256)
            } else if key.hasSuffix(".embedding_length") {
                if let value = readIntValue(type: valueType) {
                    meta.embeddingLength = value
                } else if !skipValue(type: valueType) {
                    break
                }
            } else if key.hasSuffix(".context_length") {
                if let value = readIntValue(type: valueType) {
                    meta.contextLength = value
                } else if !skipValue(type: valueType) {
                    break
                }
            } else if key.hasSuffix(".block_count") {
                if let value = readIntValue(type: valueType) {
                    meta.layerCount = value
                } else if !skipValue(type: valueType) {
                    break
                }
            } else if key.hasSuffix(".attention.head_count") {
                if let value = readIntValue(type: valueType) {
                    meta.headCount = value
                } else if !skipValue(type: valueType) {
                    break
                }
            } else if key == "tokenizer.ggml.padding_token_id" {
                if let value = readIntValue(type: valueType) {
                    meta.padTokenId = value
                } else if !skipValue(type: valueType) {
                    break
                }
            } else if key.hasSuffix(".pooling_type") {
                if let value = readIntValue(type: valueType) {
                    switch value {
                    case 1: meta.pooling = .mean
                    case 2: meta.pooling = .firstToken
                    case 3: meta.pooling = .lastToken
                    default: break
                    }
                } else if !skipValue(type: valueType) {
                    break
                }
            } else {
                if !skipValue(type: valueType) { break }
            }
        }
        return meta
    }
}

// MARK: - Resolution

enum EmbeddingProfileResolver {
    /// Longest input the transformer backend keeps. Long-context embedders
    /// (Qwen3, ModernBERT) advertise 32K+ positions; chunks the indexers
    /// produce are far shorter, and the per-batch token budget bounds memory.
    static let maxSequenceCap = 8192

    /// Resolve the stored selection to a runnable profile. Pure apart from
    /// the bundle reads, so tests drive it with fixture directories.
    static func resolve(
        settings: EmbeddingSettings,
        locate: (String) -> URL? = locateInstalled(modelId:)
    ) -> Result<EmbeddingProfile, EmbeddingProfileError> {
        guard let modelId = settings.selectedModelId, !EmbeddingProfile.isBuiltInId(modelId) else {
            return .success(.builtIn)
        }
        let allowTrex = EmbeddingDetection.isTrexEmbeddingSelected(modelId: modelId)
        let stored = settings.selectedModelPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let candidates = [stored, locate(modelId)].compactMap { $0 }
        guard
            let directory = candidates.first(where: { dir in
                let useTrex = allowTrex || EmbeddingDetection.isTrexEmbeddingSelected(directory: dir, modelId: modelId)
                return EmbeddingBundleInfo.isBundleDirectory(dir, allowTrexGGUF: useTrex)
            })
        else {
            return .failure(.modelNotInstalled(modelId: modelId))
        }
        return profile(modelId: modelId, directory: directory, catalogEntry: EmbeddingModelCatalog.entry(for: modelId))
    }

    static func profile(
        modelId: String,
        directory: URL,
        catalogEntry: EmbeddingModelCatalog.Entry?
    ) -> Result<EmbeddingProfile, EmbeddingProfileError> {
        let useTrex = EmbeddingDetection.isTrexEmbeddingSelected(directory: directory, modelId: modelId)
        guard let info = EmbeddingBundleInfo.read(at: directory, allowTrexInspection: useTrex) else {
            return .failure(.modelNotInstalled(modelId: modelId))
        }
        guard info.hasWeights else {
            return .failure(
                .unsupportedModel(
                    modelId: modelId,
                    reason: useTrex ? "the bundle has no model weights." : "the bundle has no safetensors weights."
                ))
        }
        guard info.hasTokenizer else {
            return .failure(.unsupportedModel(modelId: modelId, reason: "the bundle has no tokenizer."))
        }

        let backend: EmbeddingBackend
        let modelType: String
        switch EmbeddingDetection.runtimeSupport(of: info, directory: directory, modelId: modelId) {
        case .model2vec:
            backend = .model2vec
            modelType = "model2vec"
        case .transformer(let type):
            backend = .transformer
            modelType = type
        case .unsupported(let reason):
            return .failure(.unsupportedModel(modelId: modelId, reason: reason))
        }

        guard let dimension = info.hiddenSize ?? catalogEntry?.dimension, dimension > 0 else {
            return .failure(
                .unsupportedModel(
                    modelId: modelId,
                    reason: useTrex
                        ? "the bundle does not declare an embedding hidden size."
                        : "config.json does not declare a hidden size."
                ))
        }

        let positionOffset =
            ["roberta", "xlm-roberta"].contains(modelType) ? (info.padTokenId ?? 1) + 1 : 0
        let lengths =
            [info.maxSequenceLength, info.maxPositionEmbeddings.map { $0 - positionOffset }]
            .compactMap { $0 }.filter { $0 > 0 }
        let maxSequence = min(lengths.min() ?? 512, maxSequenceCap)

        return .success(
            EmbeddingProfile(
                modelId: modelId,
                backend: backend,
                dimension: dimension,
                modelType: modelType,
                pooling: pooling(modelType: modelType, info: info),
                queryPrefix: info.prompt(for: .query) ?? catalogEntry?.queryPrefix ?? "",
                documentPrefix: info.prompt(for: .document) ?? catalogEntry?.documentPrefix ?? "",
                maxSequenceLength: maxSequence,
                directory: directory,
                weightBytes: info.weightBytes,
                positionOffset: positionOffset,
                layerCount: info.layerCount ?? 12,
                headCount: info.headCount ?? max(dimension / 64, 1)
            ))
    }

    static func pooling(modelType: String, info: EmbeddingBundleInfo) -> EmbeddingPooling {
        if let declared = info.declaredPooling { return declared }
        switch modelType {
        case "qwen3": return .lastToken
        case "modernbert": return .firstToken
        default: return .mean
        }
    }

    /// Where Osaurus keeps a downloaded model, falling back to bundles found
    /// in registered external sources (Hugging Face cache, LM Studio).
    static func locateInstalled(modelId: String) -> URL? {
        let managed = modelId.split(separator: "/").reduce(DirectoryPickerService.effectiveModelsDirectory()) {
            $0.appendingPathComponent(String($1), isDirectory: true)
        }
        let allowTrex = EmbeddingDetection.isTrexEmbeddingSelected(directory: managed, modelId: modelId)
        if EmbeddingBundleInfo.isBundleDirectory(managed, allowTrexGGUF: allowTrex) {
            return managed
        }
        return ExternalModelLocator.path(forId: modelId)
    }
}

extension EmbeddingBundleInfo {
    /// Prompt keys sentence-transformers bundles use for each side of retrieval.
    func prompt(for role: EmbeddingRole) -> String? {
        let keys: [String]
        switch role {
        case .query: keys = ["query", "search_query", "Retrieval-query"]
        case .document: keys = ["document", "passage", "search_document", "corpus", "Retrieval-document"]
        case .raw: return nil
        }
        return keys.lazy.compactMap { prompts[$0] }.first
    }
}
