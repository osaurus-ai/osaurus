//
//  ModelMetadataParser.swift
//  osaurus
//
//  Single source of truth for extracting metadata from model repo IDs:
//  parameter count, quantization level, and display-friendly names.
//

import Foundation

enum ModelMetadataParser {
    // MARK: - Memoization

    // `parameterCount` / `quantization` are read while building every
    // Local Models table row and on detail body evaluations. Both are pure functions of an
    // immutable repo ID, so the regex work is cached the first time an ID is seen and
    // returned for free thereafter. Lock-guarded because the parser is nonisolated and
    // can be reached from background discovery tasks as well as the main actor.
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var parameterCountCache: [String: String?] = [:]
    private nonisolated(unsafe) static var quantizationCache: [String: String?] = [:]

    private static let parameterCountRegexes: [NSRegularExpression] = {
        let patterns = [
            #"(\d+\.?\d*)[bm](?:-|$|\s|[^a-z])"#,
            #"(\d+\.?\d*)b-"#,
            #"-(\d+\.?\d*)[bm]-"#,
            #"[- ](\d+\.?\d*)[bm]$"#,
            #"e(\d+)[bm]"#,
            #"a(\d+)[bm]"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    }()

    /// Extracts parameter count from a repo ID (e.g., "1.7B", "7B", "270M")
    static func parameterCount(from repoId: String) -> String? {
        cacheLock.lock()
        if let cached = parameterCountCache[repoId] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let result = computeParameterCount(from: repoId)

        cacheLock.lock()
        parameterCountCache[repoId] = result
        cacheLock.unlock()
        return result
    }

    /// Parameter count in billions parsed from a repo ID (e.g. "7B" -> 7.0,
    /// "270M" -> 0.27). Returns `nil` when no size token is present. Pure
    /// function of the (immutable) repo ID, so it inherits `parameterCount`'s
    /// memoization.
    static func parameterCountBillions(from repoId: String) -> Double? {
        guard let params = parameterCount(from: repoId) else { return nil }
        let text = params.uppercased()
        guard let num = Double(text.dropLast()) else { return nil }
        return text.hasSuffix("M") ? num / 1000.0 : num
    }

    private static func computeParameterCount(from repoId: String) -> String? {
        // Precision suffixes such as JANG_6M are storage labels, not six million parameters.
        let text = familySegments(from: repoId).joined(separator: "-").lowercased()
        for regex in parameterCountRegexes {
            let range = NSRange(text.startIndex..., in: text)
            if let match = regex.firstMatch(in: text, options: [], range: range),
                let numRange = Range(match.range(at: 1), in: text)
            {
                let number = String(text[numRange])
                let fullMatch = String(text[Range(match.range, in: text)!]).uppercased()
                return "\(number)\(fullMatch.contains("M") ? "M" : "B")"
            }
        }
        return nil
    }

    /// Extracts quantization level from a repo ID (e.g., "4-bit", "8-bit", "FP16")
    static func quantization(from repoId: String) -> String? {
        cacheLock.lock()
        if let cached = quantizationCache[repoId] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let result: String?
        if let bits = extractBitWidth(from: repoId) {
            result = "\(bits)-bit"
        } else {
            result = precisionFormat(from: repoId)
        }

        cacheLock.lock()
        quantizationCache[repoId] = result
        cacheLock.unlock()
        return result
    }

    /// Extracts quantization in Ollama-compatible format (e.g., "Q4_0", "Q4_K_M", "FP16")
    static func quantizationOllama(from repoId: String) -> String? {
        if let bits = extractBitWidth(from: repoId) {
            return bits.contains(".") ? "\(bits)-bit" : "Q\(bits)_0"
        }
        if let gguf = extractGGUFQuantization(from: repoId) {
            return gguf
        }
        return precisionFormat(from: repoId)
    }

    // Compiled once: `simpleName` runs from `ModelCardContent.init` on every
    // SwiftUI body evaluation of the catalog / Top Picks cards, so compiling
    // these per call blocked the main thread (APPLE-MACOS-3PY app hang).
    // Whole word patterns to drop entirely (case insensitive via inline flag).
    private static let simpleNameDropRegexes: [NSRegularExpression] = {
        let patterns: [String] = [
            #"(?i)\bmxfp\d+\b"#,  // mxfp4
            #"(?i)\bnvfp\d+\b"#,  // nvfp4
            #"(?i)\b(?:fp(?:8|16|32)|f(?:16|32))\b"#,  // fp8 / fp16 / f16 / fp32 / f32
            #"(?i)\bbf16\b"#,
            #"(?i)\bexl3\b"#,
            #"(?i)\b\d+(?:\.\d+)?bpw\b"#,  // EXL3 bitrate suffixes (4.0bpw, 4.25bpw)
            #"(?i)\bi?q\d+(_[a-z0-9]+)*\b"#,  // q4_0, q4_k_m, q8_k_m, iq4_xs, q1_0_g128, q4_0_4_4
            #"(?i)\btq[12]_0\b"#,  // ternary GGUF labels (tq1_0, tq2_0)
            #"(?i)\b\d+(?:\.\d+)?-?bit\b"#,  // 4bit, 4-bit, 8-bit, 1.75bit, 1.75-bit
            #"(?i)\bternary\b"#,  // ternary / two-bit storage variant
            #"(?i)\bmlx\b"#,
            #"(?i)\bit\b"#,  // "it" = instruction tuned
            #"(?i)\binstruct\b"#,
            #"(?i)\bchat\b"#,
            #"(?i)\bjangtq[_0-9a-z]*\b"#,  // TurboQuant variants (JANGTQ4, JANGTQ_K)
            #"(?i)\bjang(?:ht|h)(?:\d+(?:\.\d+)?)?\b"#,  // JANGH / JANGHT packed variants
            #"(?i)\bjang\b"#,  // plain affine JANG storage marker
            #"(?i)\ba\d+(\.\d+)?b\b"#,  // A3B / A2.5B active param count
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    /// "Qwen3.6" -> "Qwen 3.6": a known family name followed by a version digit.
    private static let familyVersionSpacingRegex = try? NSRegularExpression(
        pattern: #"(?i)(qwen|gemma|llama|phi|mistral|deepseek|granite)(\d)"#
    )

    private static let whitespaceRunRegex = try? NSRegularExpression(pattern: #"\s+"#)

    /// EXL3 head-bitwidth token (`h6`, `h8`, …) stripped only alongside an
    /// EXL3 / `bpw` marker so unrelated model names like `MiniMax-H3` stay intact.
    private static let exl3OrBpwMarkerRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:^|[-_/\s.])(?:exl3|\d+(?:\.\d+)?bpw)(?=$|[-_/\s.])"#
    )
    private static let exl3HeadBitsDropRegex = try? NSRegularExpression(
        pattern: #"(?i)\bh\d+\b"#
    )
    private static let exl3HeadBitsSegmentRegex = try? NSRegularExpression(
        pattern: #"^h\d+$"#,
        options: .caseInsensitive
    )

    /// Strips developer-oriented tokens (quantization, MoE active-param notation,
    /// MLX/instruction-tuned suffixes, TurboQuant labels) from a friendly name
    static func simpleName(from name: String) -> String {
        var text = name
        let hasExl3OrBpw: Bool = {
            guard let re = exl3OrBpwMarkerRegex else { return false }
            let r = NSRange(text.startIndex..., in: text)
            return re.firstMatch(in: text, range: r) != nil
        }()

        for re in simpleNameDropRegexes {
            let r = NSRange(text.startIndex..., in: text)
            text = re.stringByReplacingMatches(in: text, range: r, withTemplate: "")
        }
        if hasExl3OrBpw, let re = exl3HeadBitsDropRegex {
            let r = NSRange(text.startIndex..., in: text)
            text = re.stringByReplacingMatches(in: text, range: r, withTemplate: "")
        }

        // insert a space between known family names and the version digit that follows
        if let re = familyVersionSpacingRegex {
            let r = NSRange(text.startIndex..., in: text)
            text = re.stringByReplacingMatches(in: text, range: r, withTemplate: "$1 $2")
        }

        // collapse repeated whitespace and trim
        if let re = whitespaceRunRegex {
            let r = NSRange(text.startIndex..., in: text)
            text = re.stringByReplacingMatches(in: text, range: r, withTemplate: " ")
        }
        text = text.trimmingCharacters(in: .whitespaces)

        return text.isEmpty ? name : text
    }

    /// Converts a Hugging Face repo ID to a display-friendly name.
    static func friendlyName(from repoId: String) -> String {
        let last = repoId.split(separator: "/").last.map(String.init) ?? repoId
        return last.replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "llama", with: "Llama", options: .caseInsensitive)
            .replacingOccurrences(of: "qwen", with: "Qwen", options: .caseInsensitive)
            .replacingOccurrences(of: "gemma", with: "Gemma", options: .caseInsensitive)
            .replacingOccurrences(of: "deepseek", with: "DeepSeek", options: .caseInsensitive)
            .replacingOccurrences(of: "granite", with: "Granite", options: .caseInsensitive)
            .replacingOccurrences(of: "mistral", with: "Mistral", options: .caseInsensitive)
            .replacingOccurrences(of: "phi", with: "Phi", options: .caseInsensitive)
    }

    // MARK: - Family grouping

    /// Hyphen-delimited repo-id segments that encode precision, quantization,
    /// or delivery format rather than model identity. Stripping them from a
    /// repo id yields the "family" the catalog groups by: precision variants
    /// of the same model (MXFP4 vs MXFP8 vs QAT vs JANGTQ…) collapse into one
    /// card, while genuinely different sizes (9B vs 35B, E2B vs E4B) keep
    /// their size tokens and stay separate.
    private static let variantSegmentRegexes: [NSRegularExpression] = {
        let patterns = [
            #"^mxfp\d+$"#,  // MXFP4 / MXFP8
            #"^nvfp\d+$"#,  // NVFP4
            #"^qat$"#,  // quantization-aware-training marker
            #"^jangtq[_0-9a-z]*$"#,  // JANGTQ / JANGTQ4 / JANGTQ_K TurboQuant
            #"^jang_?\d+[a-z]?$"#,  // JANG_4M / JANG_2S mixed precision
            #"^jang(?:ht|h)(?:\d+(?:\.\d+)?)?$"#,  // JANGH / JANGHT packed variants
            #"^jang$"#,  // plain affine JANG storage
            #"^exl3(?:_\d+(?:\.\d+)?bpw)?$"#,  // EXL3 / EXL3_3.5bpw format marker
            #"^\d+(?:\.\d+)?bpw(?:_h\d+)?(?:_exl3)?$"#,  // 4.0bpw / 4.25bpw_h6 / 4.0bpw_exl3
            #"^ternary$"#,  // ternary / two-bit storage variant
            #"^\d+(?:\.\d+)?-?bit$"#,  // 4bit / 8bit / 4-bit / 1.75bit / 1.75-bit
            #"^(fp8|fp16|f16|bf16|fp32|f32)$"#,
            #"^(?:i?q\d+(_[a-z0-9]+)*|tq[12]_0)$"#,  // GGUF-style q4_0 / q4_k_m / q8_k_m / iq4_xs / q1_0_g128 / q4_0_4_4
            #"^mtp$"#,  // multi-token-prediction speculative decode build
            #"^mlx$"#,
        ]
        return patterns.compactMap {
            try? NSRegularExpression(pattern: $0, options: .caseInsensitive)
        }
    }()

    private nonisolated(unsafe) static var familyKeyCache: [String: String] = [:]
    private nonisolated(unsafe) static var familyDisplayNameCache: [String: String] = [:]

    /// Lowercased grouping key for collapsing precision/quant variants of the
    /// same model into a single catalog card. Keeps the org prefix so families
    /// never merge across publishers. Falls back to the full lowercased id
    /// when stripping would leave nothing.
    static func familyKey(from repoId: String) -> String {
        cacheLock.lock()
        if let cached = familyKeyCache[repoId] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let kept = familySegments(from: repoId)
        let org = repoId.split(separator: "/").dropLast().joined(separator: "/")
        let tail =
            kept.isEmpty
            ? (repoId.split(separator: "/").last.map(String.init) ?? repoId)
            : kept.joined(separator: "-")
        let result = (org.isEmpty ? tail : "\(org)/\(tail)").lowercased()

        cacheLock.lock()
        familyKeyCache[repoId] = result
        cacheLock.unlock()
        return result
    }

    /// Display title for a family card: the repo tail with variant segments
    /// removed, run through the friendly-name capitalization and the
    /// developer-token stripper (drops "it"/"instruct"/active-param notation).
    static func familyDisplayName(from repoId: String) -> String {
        cacheLock.lock()
        if let cached = familyDisplayNameCache[repoId] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let result: String
        let kept = familySegments(from: repoId)
        if kept.isEmpty {
            result = simpleName(from: friendlyName(from: repoId))
        } else {
            let joined = kept.joined(separator: "-")
            let name = simpleName(from: friendlyName(from: joined))
            result = name.isEmpty ? friendlyName(from: repoId) : name
        }

        cacheLock.lock()
        familyDisplayNameCache[repoId] = result
        cacheLock.unlock()
        return result
    }

    /// Repo-tail segments with precision/quant/delivery tokens removed,
    /// original casing preserved.
    private static func familySegments(from repoId: String) -> [String] {
        let tail = repoId.split(separator: "/").last.map(String.init) ?? repoId
        let hasExl3OrBpw: Bool = {
            guard let re = exl3OrBpwMarkerRegex else { return false }
            let r = NSRange(tail.startIndex..., in: tail)
            return re.firstMatch(in: tail, range: r) != nil
        }()
        return tail.split(separator: "-").map(String.init).filter { segment in
            let range = NSRange(segment.startIndex..., in: segment)
            if hasExl3OrBpw, let headRe = exl3HeadBitsSegmentRegex,
                headRe.firstMatch(in: segment, options: [], range: range) != nil
            {
                return false
            }
            return !variantSegmentRegexes.contains {
                $0.firstMatch(in: segment, options: [], range: range) != nil
            }
        }
    }

    // MARK: - Private

    private static func extractBitWidth(from repoId: String) -> String? {
        let text = repoId.lowercased()
        let range = NSRange(text.startIndex..., in: text)
        if let regex = try? NSRegularExpression(
            pattern: #"(?:^|[-_/\s])(\d+(?:\.\d+)?)-?bit(?=$|[-_/\s.])"#,
            options: .caseInsensitive
        ),
            let match = regex.firstMatch(in: text, options: [], range: range),
            let numRange = Range(match.range(at: 1), in: text)
        {
            return String(text[numRange])
        }
        // Fractional sub-2-bit shorthand (e.g. `1.75b`, `1.58b`) without
        // matching standard parameter counts like `1.7B` or `7B`.
        if let regex = try? NSRegularExpression(
            pattern: #"(?:^|[-_/\s])(1\.58|1\.75)b(?=$|[-_/\s.])"#,
            options: .caseInsensitive
        ),
            let match = regex.firstMatch(in: text, options: [], range: range),
            let numRange = Range(match.range(at: 1), in: text)
        {
            return String(text[numRange])
        }
        return nil
    }

    private static func extractGGUFQuantization(from repoId: String) -> String? {
        let text = repoId.lowercased()
        guard
            let match = text.range(
                of: #"(?:^|[-_/.])(?:i?q[1-8](?:_[01k]|_(?:xxs|xs|s|m|l|xl|nl))(?:_(?:xxs|xs|s|m|l|xl|g\d+|\d+_\d+))?|tq[12]_0)(?=$|[-_/.])"#,
                options: .regularExpression
            )
        else { return nil }
        return String(text[match])
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_/."))
            .uppercased()
    }

    private static func precisionFormat(from repoId: String) -> String? {
        let text = repoId.lowercased()
        if let match = text.range(
            of: #"mxfp(\d+)"#,
            options: .regularExpression
        ) {
            return String(text[match]).uppercased()
        }
        if let match = text.range(
            of: #"nvfp(\d+)"#,
            options: .regularExpression
        ) {
            return String(text[match]).uppercased()
        }
        if let match = text.range(
            of: #"jangtq[_0-9a-z]*"#,
            options: .regularExpression
        ) {
            // Underscore suffixes (`JANGTQ_K`) read as "JANGTQ K" in the UI,
            // matching the JANG mixed-precision label treatment below.
            return String(text[match]).uppercased().replacingOccurrences(of: "_", with: " ")
        }
        if let match = text.range(of: #"jang(?:ht|h)\d+(?:\.\d+)?"#, options: .regularExpression) {
            return String(text[match]).uppercased()
        }
        if let match = text.range(of: #"(^|[-_/])jang(?:ht|h)($|[-_/])"#, options: .regularExpression) {
            let trimmed = String(text[match]).trimmingCharacters(in: CharacterSet(charactersIn: "-_/"))
            return trimmed.uppercased()
        }
        // JANG mixed-precision labels (`JANG_4M`/`4K`/`2L`/`2S`): the leading
        // digit encodes the dominant bit-class (4 ≈ 4-bit, 2 ≈ 2-bit). Surface
        // the label (e.g. "JANG 4M") so the Quant column reflects precision
        // instead of showing "—" for these rows. Checked after `jangtq` so the
        // TurboQuant variants keep their own label.
        if let match = text.range(
            of: #"jang_?\d+[a-z]?"#,
            options: .regularExpression
        ) {
            return String(text[match]).uppercased().replacingOccurrences(of: "_", with: " ")
        }
        // EXL3 / bits-per-weight precision labels:
        //   - `EXL3`, `EXL3-4.0bpw`, `EXL3_3.5bpw`, `EXL3-h6-4.25bpw`
        //   - `4.0bpw-exl3`, `4.25bpw-h6-exl3`, `4.0bpw-h6`, `3.75bpw`
        let hasExl3Token =
            text.range(of: #"(?:^|[-_/.])exl3(?=$|[-_/.])"#, options: .regularExpression) != nil
        let bpwToken: String? = {
            guard let match = text.range(
                of: #"(?:^|[-_/.])\d+(?:\.\d+)?bpw(?=$|[-_/.])"#,
                options: .regularExpression
            ) else { return nil }
            return String(text[match]).trimmingCharacters(in: CharacterSet(charactersIn: "-_/."))
        }()
        if hasExl3Token {
            if let bpwToken {
                return "EXL3 \(bpwToken)"
            }
            return "EXL3"
        }
        if let bpwToken {
            let hasHeadBits =
                text.range(of: #"(?:^|[-_/.])h\d+(?=$|[-_/.])"#, options: .regularExpression) != nil
            return hasHeadBits ? "EXL3 \(bpwToken)" : bpwToken
        }
        // GGUF quantization labels (`Q1_0_G128`, `Q2_K`, `Q3_K`, `Q4_0_4_4`,
        // `Q4_K_M`, `Q4_K_S`, `Q5_K_M`, `Q6_K`, `Q8_0`, `IQ4_XS`, `IQ4_NL`,
        // `Q4_0`, `TQ1_0`, `TQ2_0`, etc.).
        if let gguf = extractGGUFQuantization(from: repoId) {
            return gguf
        }
        // Bonsai's ternary checkpoint uses plain affine JANG storage. Ternary
        // is the useful precision label; the trailing `JANG` token identifies
        // the storage format rather than a separate model family.
        if text.contains("ternary") { return "Ternary" }
        if text.range(
            of: #"(^|[-_/])jang($|[-_/])"#,
            options: .regularExpression
        ) != nil {
            return "JANG"
        }
        if text.range(
            of: #"(?:^|[-_/.])fp8(?=$|[-_/.])"#,
            options: .regularExpression
        ) != nil {
            return "FP8"
        }
        if text.contains("fp16") { return "FP16" }
        if text.contains("bf16") { return "BF16" }
        if text.contains("fp32") { return "FP32" }
        if text.range(
            of: #"(?:^|[-_/.])f16(?=$|[-_/.])"#,
            options: .regularExpression
        ) != nil {
            return "F16"
        }
        if text.range(
            of: #"(?:^|[-_/.])f32(?=$|[-_/.])"#,
            options: .regularExpression
        ) != nil {
            return "F32"
        }
        return nil
    }
}
