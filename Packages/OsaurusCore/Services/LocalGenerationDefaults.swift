//
//  LocalGenerationDefaults.swift
//  osaurus
//
//  Reads sampling defaults from a locally-installed model bundle and
//  surfaces them (max_new_tokens / temperature / top_p / top_k / min_p /
//  repetition_penalty / do_sample) so osaurus can honor them when the
//  OpenAI-wire request omits the
//  corresponding field.
//
//  Two sources are consulted, primary → fallback:
//
//    1. `jang_config.json > chat > sampling_defaults` — present on JANG /
//       JANGTQ bundles that ship the newer chat-metadata schema (DSV4,
//       Kimi K2.6, newer Gemma-4 / Qwen-3.6 JANG snapshots). These are
//       authoritative for JANG converters — the DSV4
//       `convert_dsv4_jangtq.py` reads `inference/generate.py` defaults
//       directly and stamps them here, which may differ from the source
//       model's generic `generation_config.json` (e.g. DSV4 uses
//       temp=0.6, while upstream HF ships temp=1.0).
//
//    2. `generation_config.json` — Hugging Face's standard
//       sampling-defaults file, shipped with every instruction-tuned
//       checkpoint regardless of quantization format (base MLX, MXFP4,
//       JANG, JANGTQ, FP16, …). osaurus mirrors vmlx's
//       `GenerationConfigFile` sampling fields so the app and direct-engine
//       paths use the same bundle defaults.
//
//  Ignoring these served, e.g., Qwen 3.5 397B-A17B at 0.7 temperature when
//  its recipe specifies 0.6, Gemma-4 26B-A4B with top_k disabled when the
//  recipe specifies top_k=64, and (with the new JANG schema)
//  DSV4-Flash-JANGTQ at upstream's temp=1.0 rather than DeepSeek's tuned
//  temp=0.6 shipped in the JANG config.
//
//  Bundles that ship BOTH files get the JANG `chat.sampling_defaults`
//  applied first, with any fields the JANG config omits filled from
//  `generation_config.json`. Bundles that ship neither return `.empty`
//  and the caller falls back to vmlx's own `GenerateParameters` defaults
//  after request and server-runtime overrides.
//
//  We intentionally do NOT chase `jang_config.source_model.name` to
//  re-resolve from the source model's own config directory — that
//  indirection would couple cache invalidation between two caches, and
//  the JANG converter already stamps whatever defaults it wants honored
//  into `chat.sampling_defaults` directly.
//

import Foundation
import Darwin
import CoreFoundation

enum LocalGenerationDefaults {

    struct Defaults: Sendable, Equatable {
        var maxTokens: Int?
        var temperature: Float?
        var topP: Float?
        var topK: Int?
        var minP: Float?
        var repetitionPenalty: Float?
        /// vLLM/OpenAI parameters. HuggingFace's `GenerationConfig` has neither,
        /// which is why they were skipped here originally — but model authors
        /// write them into `generation_config.json` anyway, because that is
        /// where a bundle's sampling defaults live in practice. Qwen3 publishes
        /// `presence_penalty: 1.5` for non-thinking operation.
        var presencePenalty: Float?
        var frequencyPenalty: Float?
        /// Model-declared token exclusions. Nil inherits; an explicit empty list clears an overlay.
        var suppressTokens: [Int]?
        var doSample: Bool?

        /// Optional bundle-owned overlays for thinking and non-thinking/instruct turns.
        /// Keep the complete sampling objects so selecting a mode cannot drop any field.
        var thinkingSamplingData: Data?
        var instructSamplingData: Data?
        var defaultThinkingEnabled: Bool?

        func resolvingThinking(_ enabled: Bool?) -> Defaults {
            let modeData: Data?
            switch enabled {
            case true?: modeData = thinkingSamplingData
            case false?: modeData = instructSamplingData
            case nil: modeData = nil
            }
            guard let data = modeData,
                let sampling = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return self }
            return LocalGenerationDefaults.merge(
                primary: LocalGenerationDefaults.extractSamplingFields(from: sampling),
                fallback: self
            )
        }

        static let empty = Defaults()
    }

    /// A lookup may read disk while a repair, directory change or unload invalidates
    /// metadata. An old read must neither repopulate the cache nor serve stale defaults.
    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Defaults] = [:]
        private var generation: UInt64 = 0

        func resolve(key: String, load: () -> Defaults, shouldCache: (Defaults) -> Bool) -> Defaults {
            while true {
                lock.lock()
                if let hit = values[key] {
                    lock.unlock()
                    return hit
                }
                let startedGeneration = generation
                lock.unlock()
                let value = load()
                let cacheable = shouldCache(value)
                lock.lock()
                guard generation == startedGeneration else {
                    lock.unlock()
                    continue
                }
                if cacheable { values[key] = value }
                lock.unlock()
                return value
            }
        }

        func invalidate() {
            lock.lock()
            generation &+= 1
            values.removeAll()
            lock.unlock()
        }
    }

    private static nonisolated let cache = Cache()

    /// Resolve model-owned defaults. Provisional cold-discovery misses are never cached.
    static func defaults(forModelId modelId: String) -> Defaults {
        cache.resolve(key: modelId.lowercased(), load: { load(modelId: modelId) }) { resolved in
            resolved != .empty || ModelManager.isLocalModelsCacheWarm
        }
    }

    /// Call when models or metadata change so subsequent requests re-read disk.
    static func invalidate() {
        cache.invalidate()
    }

    /// Repair the known Laguna XS 2.1 sampling-metadata packaging mistake
    /// before vMLX constructs the model container.
    ///
    /// Laguna XS 2.1 was trained and released with `top_k = 20`, but some
    /// bundles shipped a missing or different value in one of the two files
    /// consumed by the app/runtime:
    ///
    /// - `generation_config.json`
    /// - `jang_config.json > chat > sampling_defaults`
    ///
    /// This is deliberately a bundle migration, not a hidden sampler clamp.
    /// It applies only when `config.json` identifies the Laguna runtime and
    /// either JANG provenance or the resolved model name identifies
    /// `Laguna-XS-2.1`. Explicit per-request `top_k` still wins later in
    /// `MLXBatchAdapter.effectiveGenerationSettings`.
    ///
    /// Returns the filenames changed. A recognized bundle with malformed or
    /// unwritable metadata throws so the caller can refuse the load honestly
    /// instead of silently running with the known-bad sampling contract.
    static func repairLagunaXS21TopKIfNeeded(
        at directory: URL,
        modelName: String
    ) throws -> [String] {
        let modelNameMatches = isLagunaXS21Identifier(modelName)
        let configURL = directory.appendingPathComponent("config.json")

        func requireLagunaRuntimeConfig() throws -> [String: Any] {
            guard let configData = readSmallConfigFile(configURL) else {
                throw repairError(
                    code: 1,
                    description: "Laguna XS 2.1 config.json is unreadable."
                )
            }
            do {
                guard
                    let decoded = try JSONSerialization.jsonObject(with: configData)
                        as? [String: Any]
                else {
                    throw repairError(
                        code: 1,
                        description: "Laguna XS 2.1 config.json is malformed."
                    )
                }
                return decoded
            } catch {
                throw repairError(
                    code: 1,
                    description: "Laguna XS 2.1 config.json is malformed.",
                    underlying: error
                )
            }
        }

        // The model name alone is insufficient: an unrelated runtime can use
        // an arbitrary display name. Verify the Laguna architecture before
        // interpreting any malformed JANG metadata as a Laguna XS load error.
        var verifiedLagunaRuntime = false
        if modelNameMatches {
            let config = try requireLagunaRuntimeConfig()
            guard (config["model_type"] as? String)?.lowercased() == "laguna" else {
                return []
            }
            verifiedLagunaRuntime = true
        }

        let jangURL = directory.appendingPathComponent("jang_config.json")
        let jangExists = FileManager.default.fileExists(atPath: jangURL.path)
        var jangRoot: [String: Any]?
        if jangExists {
            guard let jangData = readSmallConfigFile(jangURL) else {
                guard modelNameMatches else { return [] }
                throw repairError(
                    code: 2,
                    description: "Laguna XS 2.1 jang_config.json is unreadable."
                )
            }
            do {
                guard
                    let decoded = try JSONSerialization.jsonObject(with: jangData)
                        as? [String: Any]
                else {
                    guard modelNameMatches else { return [] }
                    throw repairError(
                        code: 2,
                        description: "Laguna XS 2.1 jang_config.json is malformed."
                    )
                }
                jangRoot = decoded
            } catch {
                guard modelNameMatches else { return [] }
                throw repairError(
                    code: 2,
                    description: "Laguna XS 2.1 jang_config.json is malformed.",
                    underlying: error
                )
            }
        }

        let sourceName =
            ((jangRoot?["source_model"] as? [String: Any])?["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard modelNameMatches || sourceName.map(isLagunaXS21Identifier) == true else {
            return []
        }

        if !verifiedLagunaRuntime {
            let config = try requireLagunaRuntimeConfig()
            guard (config["model_type"] as? String)?.lowercased() == "laguna" else {
                return []
            }
        }

        let generationURL = directory.appendingPathComponent("generation_config.json")
        var generation: [String: Any]
        if FileManager.default.fileExists(atPath: generationURL.path) {
            guard let generationData = readSmallConfigFile(generationURL) else {
                throw repairError(
                    code: 3,
                    description: "Laguna XS 2.1 generation_config.json is unreadable."
                )
            }
            do {
                guard
                    let decoded = try JSONSerialization.jsonObject(with: generationData)
                        as? [String: Any]
                else {
                    throw repairError(
                        code: 3,
                        description: "Laguna XS 2.1 generation_config.json is malformed."
                    )
                }
                generation = decoded
            } catch {
                throw repairError(
                    code: 3,
                    description: "Laguna XS 2.1 generation_config.json is malformed.",
                    underlying: error
                )
            }
        } else {
            generation = [:]
        }

        var writes: [(url: URL, object: [String: Any])] = []
        if !isExactlyTopK20(generation["top_k"]) {
            generation["top_k"] = 20
            writes.append((generationURL, generation))
        }

        if var jang = jangRoot {
            var rootSampling = jang["sampling_defaults"] as? [String: Any] ?? [:]
            var chat = jang["chat"] as? [String: Any] ?? [:]
            var sampling = chat["sampling_defaults"] as? [String: Any] ?? [:]
            if !isExactlyTopK20(sampling["top_k"])
                || !isExactlyTopK20(rootSampling["top_k"])
            {
                rootSampling["top_k"] = 20
                sampling["top_k"] = 20
                jang["sampling_defaults"] = rootSampling
                chat["sampling_defaults"] = sampling
                jang["chat"] = chat
                writes.append((jangURL, jang))
            }
        }

        for write in writes {
            let data = try JSONSerialization.data(
                withJSONObject: write.object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            try data.write(to: write.url, options: .atomic)
        }

        if !writes.isEmpty {
            invalidate()
        }
        return writes.map(\.url.lastPathComponent)
    }

    /// Stamp the narrowly proven Ornith 1.5 35B MTP safety decision into an
    /// already-downloaded bundle that predates the corrected Hub sidecar.
    ///
    /// This is deliberately metadata-driven and idempotent. It does not match
    /// the broad Ornith or Qwen families: the identifier must be Ornith 1.5
    /// 35B-A3B, `config.json` must declare the Qwen 3.5 MoE architecture, and
    /// the bundle must contain MTP evidence. Ornith 9B, Qwen 3.8 27B,
    /// Flash-Next, and future unrelated MTP bundles therefore never enter the
    /// write path.
    ///
    /// Returns true only when `vmlx_mtp_tuning.json` was changed. A recognized
    /// bundle with malformed/unwritable metadata throws so the caller refuses
    /// the load instead of silently allowing a known-regressive manual mode.
    static func repairOrnith15A3BManualMTPBlockIfNeeded(
        at directory: URL,
        modelName: String
    ) throws -> Bool {
        let identifiers = [modelName, directory.lastPathComponent]
        guard identifiers.contains(where: isOrnith15A3BIdentifier) else {
            return false
        }

        let configURL = directory.appendingPathComponent("config.json")
        guard let configData = readSmallConfigFile(configURL) else {
            throw repairError(
                code: 20,
                description: "Ornith 1.5 35B config.json is unreadable."
            )
        }
        let config: [String: Any]
        do {
            guard
                let decoded = try JSONSerialization.jsonObject(with: configData)
                    as? [String: Any]
            else {
                throw repairError(
                    code: 20,
                    description: "Ornith 1.5 35B config.json is malformed."
                )
            }
            config = decoded
        } catch {
            throw repairError(
                code: 20,
                description: "Ornith 1.5 35B config.json is malformed.",
                underlying: error
            )
        }

        let modelType = (config["model_type"] as? String)?.lowercased()
        let architectures = (config["architectures"] as? [String]) ?? []
        guard modelType == "qwen3_5_moe",
              architectures.contains("Qwen3_5MoeForConditionalGeneration")
        else {
            return false
        }

        let tuningURL = directory.appendingPathComponent("vmlx_mtp_tuning.json")
        let tuningExists = FileManager.default.fileExists(atPath: tuningURL.path)
        var jangDeclaresMTP = false
        let jangURL = directory.appendingPathComponent("jang_config.json")
        if let jangData = readSmallConfigFile(jangURL),
           let jang = try? JSONSerialization.jsonObject(with: jangData) as? [String: Any]
        {
            let runtime = jang["runtime"] as? [String: Any]
            let mtp = jang["mtp"] as? [String: Any]
            jangDeclaresMTP = (runtime?["bundle_has_mtp"] as? Bool) == true
                || (mtp?["artifact_available"] as? Bool) == true
        }
        guard tuningExists || jangDeclaresMTP else { return false }

        var root: [String: Any] = [:]
        if tuningExists {
            guard let tuningData = readSmallConfigFile(tuningURL) else {
                throw repairError(
                    code: 21,
                    description: "Ornith 1.5 35B vmlx_mtp_tuning.json is unreadable."
                )
            }
            do {
                guard
                    let decoded = try JSONSerialization.jsonObject(with: tuningData)
                        as? [String: Any]
                else {
                    throw repairError(
                        code: 21,
                        description: "Ornith 1.5 35B vmlx_mtp_tuning.json is malformed."
                    )
                }
                root = decoded
            } catch {
                throw repairError(
                    code: 21,
                    description: "Ornith 1.5 35B vmlx_mtp_tuning.json is malformed.",
                    underlying: error
                )
            }
        }

        var native = root["native_mtp"] as? [String: Any] ?? [:]
        let alreadyBlocked = (native["blocked"] as? Bool) == true
            && (native["manual_blocked"] as? Bool) == true
        guard !alreadyBlocked else { return false }

        native["blocked"] = true
        native["manual_blocked"] = true
        let existingReason = (native["reason"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingReason.isEmpty {
            native["reason"] =
                "Ornith 1.5 35B MTP regressed versus autoregressive decode in production validation."
        }
        root["native_mtp"] = native
        let output = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try output.write(to: tuningURL, options: .atomic)
        return true
    }

    /// Match the exact Laguna XS 2.1 family boundary while allowing normal
    /// repository/display suffixes such as JANG_4M, MXFP8, or CRACK.
    ///
    /// `Laguna-XS-2.10` and arbitrary names that merely contain the token are
    /// intentionally excluded. The identifier may be a repository id
    /// (`org/repo`) or a human-readable picker name.
    private static func isLagunaXS21Identifier(_ identifier: String) -> Bool {
        let leaf = identifier.split(separator: "/", omittingEmptySubsequences: true).last
            .map(String.init) ?? identifier
        let folded = leaf.lowercased().unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "." {
                return Character(String(scalar))
            }
            return "-"
        }
        let normalized = String(folded)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return normalized == "laguna-xs-2.1"
            || normalized.hasPrefix("laguna-xs-2.1-")
    }

    private static func isOrnith15A3BIdentifier(_ identifier: String) -> Bool {
        let leaf = identifier.split(separator: "/", omittingEmptySubsequences: true).last
            .map(String.init) ?? identifier
        let folded = leaf.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(String(scalar)) : "-"
        }
        let normalized = String(folded)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return normalized == "ornith-1-5-35b-a3b"
            || normalized.hasPrefix("ornith-1-5-35b-a3b-")
    }

    private static func isExactlyTopK20(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return number.doubleValue == 20
    }

    private static func repairError(
        code: Int,
        description: String,
        underlying: Error? = nil
    ) -> NSError {
        var userInfo: [String: Any] = [NSLocalizedDescriptionKey: description]
        if let underlying {
            userInfo[NSUnderlyingErrorKey] = underlying
        }
        return NSError(
            domain: "LocalGenerationDefaults",
            code: code,
            userInfo: userInfo
        )
    }

    // MARK: - File loading

    private static func load(modelId: String) -> Defaults {
        guard let dir = localDirectory(forModelId: modelId) else {
            return .empty
        }
        return load(fromDirectory: dir)
    }

    /// Read sampling defaults from an on-disk model directory. Merges two
    /// sources in priority order, primary → fallback:
    ///
    ///   1. `jang_config.json > chat > sampling_defaults` — authoritative
    ///      when present. JANG / JANGTQ converters (DSV4, Kimi K2.6,
    ///      newer Gemma-4 / Qwen-3.6 JANG snapshots) stamp
    ///      training-recipe defaults here that can differ from the
    ///      upstream HF `generation_config.json`. Per
    ///      `jang/jang-tools/dsv4_prune/convert_dsv4_jangtq.py`, DSV4's
    ///      chat.sampling_defaults carries `temperature: 0.6` from
    ///      `inference/generate.py`, while upstream HF ships `1.0`.
    ///
    ///   2. `generation_config.json` — HuggingFace standard, present on
    ///      every instruction-tuned checkpoint. Fills any field the JANG
    ///      config left unset.
    ///
    /// Exposed so integration tests can exercise the full filesystem path
    /// without needing `ModelManager.findInstalledModel` to resolve a real
    /// install. Returns `.empty` if neither file is present or all parses
    /// fail.
    static func load(fromDirectory dir: URL) -> Defaults {
        let jang = loadJangConfigDefaults(at: dir)
        let hf = loadHuggingFaceGenerationDefaults(at: dir)
        return merge(primary: jang, fallback: hf)
    }

    private static func loadJangConfigDefaults(at dir: URL) -> Defaults {
        let url = dir.appendingPathComponent("jang_config.json")
        guard let data = readSmallConfigFile(url) else {
            return .empty
        }
        return parseJangConfig(data: data)
    }

    private static func loadHuggingFaceGenerationDefaults(at dir: URL) -> Defaults {
        let url = dir.appendingPathComponent("generation_config.json")
        guard let data = readSmallConfigFile(url) else {
            return .empty
        }
        return parse(data: data)
    }

    private static func readSmallConfigFile(_ url: URL, maxBytes: Int = 1_048_576) -> Data? {
        let path = url.path
        return path.withCString { rawPath in
            let fd = Darwin.open(rawPath, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }

            var statBuffer = stat()
            guard Darwin.fstat(fd, &statBuffer) == 0,
                (statBuffer.st_mode & S_IFMT) == S_IFREG,
                statBuffer.st_size >= 0,
                statBuffer.st_size <= maxBytes
            else {
                return nil
            }

            var data = Data(count: Int(statBuffer.st_size))
            let count = data.count
            guard count > 0 else { return Data() }
            let readCount = data.withUnsafeMutableBytes { bytes in
                Darwin.read(fd, bytes.baseAddress, count)
            }
            guard readCount == count else { return nil }
            return data
        }
    }

    private static func localDirectory(forModelId modelId: String) -> URL? {
        // Main thread: cache-only lookup — the blocking variant parks on the
        // cold-cache scan condition (up to ~10s at launch) and this is
        // reachable from SwiftUI body evaluation. Off-main callers keep the
        // authoritative blocking lookup.
        // Production-only shortcut — see LocalReasoningCapability: test
        // suites run on the main thread and expect the blocking answer.
        let cacheOnly = Thread.isMainThread && !RuntimeEnvironment.isUnderTests
        let found =
            cacheOnly
            ? ModelManager.findInstalledMLXModelFromCache(named: modelId)
            : ModelManager.findInstalledMLXModel(named: modelId)
        return found?.localDirectory
    }

    // MARK: - Parsers

    /// Pure, testable JSON parse for HuggingFace `generation_config.json`.
    /// Extracted so unit tests can feed in bundled fixtures without touching
    /// the filesystem.
    static func parse(data: Data) -> Defaults {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .empty
        }
        return extractSamplingFields(from: obj)
    }

    /// Pure, testable JSON parse for `jang_config.json`'s
    /// `chat.sampling_defaults` sub-object. The JANG schema (per
    /// `jang/jang-tools/dsv4_prune/convert_dsv4_jangtq.py`) places sampling
    /// defaults at a dotted path — everything else at the top level
    /// (quantization, source_model, crack_surgery, architecture, format,
    /// chat.reasoning mode tables, chat.tool_calling parser stamp, …) is
    /// ignored by this function. Those other fields belong to vmlx's model
    /// loader and tool-parser / reasoning-parser resolvers, not osaurus's
    /// sampling overlay.
    static func parseJangConfig(data: Data) -> Defaults {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let chat = root["chat"] as? [String: Any]
        else {
            return .empty
        }
        var defaults = extractSamplingFields(from: chat["sampling_defaults"] as? [String: Any] ?? [:])
        let samplingModes = chat["sampling_modes"] as? [String: Any]
        if let thinking = (chat["sampling_thinking"] as? [String: Any])
            ?? (samplingModes?["thinking"] as? [String: Any])
        {
            defaults.thinkingSamplingData = try? JSONSerialization.data(withJSONObject: thinking)
        }
        if let instruct = (chat["sampling_instruct"] as? [String: Any])
            ?? (samplingModes?["instruct"] as? [String: Any])
            ?? (samplingModes?["instruct_nothinking"] as? [String: Any])
            ?? (samplingModes?["non_thinking"] as? [String: Any])
        {
            defaults.instructSamplingData = try? JSONSerialization.data(withJSONObject: instruct)
        }
        if defaults.thinkingSamplingData != nil || defaults.instructSamplingData != nil {
            let reasoning = (chat["reasoning"] as? [String: Any]) ?? (root["reasoning"] as? [String: Any])
            let splitThinking = chat["thinking"] as? [String: Any]
            let templateDefaults = chat["template_kwargs_defaults"] as? [String: Any]
            let modeDefault: Bool? = {
                switch (chat["default_sampling_mode"] as? String)?.lowercased() {
                case "thinking": return true
                case "instruct", "non_thinking", "chat": return false
                default: break
                }
                switch (reasoning?["default"] as? String)?.lowercased() {
                case "on", "thinking": return true
                case "off", "chat": return false
                default: return nil
                }
            }()
            defaults.defaultThinkingEnabled =
                templateDefaults?["enable_thinking"] as? Bool
                ?? reasoning?["default_enabled"] as? Bool
                ?? splitThinking?["default"] as? Bool
                ?? modeDefault
        }
        return defaults
    }

    /// Merge two `Defaults` values field-by-field, preferring `primary` for
    /// any field it sets. Used to overlay `jang_config.json` over
    /// `generation_config.json` so a JANG bundle that sets only
    /// `temperature` gets its temperature plus whatever `top_p` / `top_k`
    /// the source model's HF config specifies.
    static func merge(primary: Defaults, fallback: Defaults) -> Defaults {
        var out = primary
        if out.maxTokens == nil { out.maxTokens = fallback.maxTokens }
        if out.temperature == nil { out.temperature = fallback.temperature }
        if out.topP == nil { out.topP = fallback.topP }
        if out.topK == nil { out.topK = fallback.topK }
        if out.minP == nil { out.minP = fallback.minP }
        if out.repetitionPenalty == nil { out.repetitionPenalty = fallback.repetitionPenalty }
        if out.presencePenalty == nil { out.presencePenalty = fallback.presencePenalty }
        if out.frequencyPenalty == nil { out.frequencyPenalty = fallback.frequencyPenalty }
        if out.suppressTokens == nil { out.suppressTokens = fallback.suppressTokens }
        if out.doSample == nil { out.doSample = fallback.doSample }
        if out.thinkingSamplingData == nil { out.thinkingSamplingData = fallback.thinkingSamplingData }
        if out.instructSamplingData == nil { out.instructSamplingData = fallback.instructSamplingData }
        if out.defaultThinkingEnabled == nil { out.defaultThinkingEnabled = fallback.defaultThinkingEnabled }
        return out
    }

    private static func extractSamplingFields(from obj: [String: Any]) -> Defaults {
        var out = Defaults()
        // Prefer the canonical valid cap, then the equivalent publisher alias.
        // Neither max_length nor context length is an output-token limit.
        out.maxTokens = readPositiveInteger(obj["max_new_tokens"])
            ?? readPositiveInteger(obj["max_tokens"])
        if let t = readFloat(obj["temperature"]) { out.temperature = t }
        if let p = readFloat(obj["top_p"]) { out.topP = p }
        if let k = readInt(obj["top_k"]) { out.topK = k }
        if let minP = readFloat(obj["min_p"]) { out.minP = minP }
        if let rp = readFloat(obj["repetition_penalty"]) { out.repetitionPenalty = rp }
        if let pp = readFloat(obj["presence_penalty"]) { out.presencePenalty = pp }
        if let fp = readFloat(obj["frequency_penalty"]) { out.frequencyPenalty = fp }
        // Use the engine's integer-array decoding contract: do not coerce booleans,
        // fractional values, or strings into token IDs, and preserve explicit [].
        if let tokens = obj["suppress_tokens"] as? [Any],
            let data = try? JSONSerialization.data(withJSONObject: tokens),
            let tokenIDs = try? JSONDecoder().decode([Int].self, from: data)
        {
            out.suppressTokens = tokenIDs
        }
        if let doSample = readBool(obj["do_sample"]) { out.doSample = doSample }
        return out
    }

    /// JSON numbers land as `NSNumber` once bridged through `JSONSerialization`.
    /// Int/Double are interchangeable at the Obj-C layer but Swift's `as? Double`
    /// rejects `NSNumber` backed by an integer literal, so we funnel through
    /// the explicit helpers instead of a single conditional cast.
    private static func readFloat(_ any: Any?) -> Float? {
        if let n = any as? NSNumber { return n.floatValue }
        return nil
    }

    private static func readPositiveInteger(_ any: Any?) -> Int? {
        guard let number = any as? NSNumber,
            CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.intValue > 0, number.decimalValue == Decimal(number.intValue)
        else { return nil }
        return number.intValue
    }

    private static func readInt(_ any: Any?) -> Int? {
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }

    private static func readBool(_ any: Any?) -> Bool? {
        if let b = any as? Bool { return b }
        if let n = any as? NSNumber { return n.boolValue }
        return nil
    }
}
