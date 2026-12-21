//
//  TrexPrivacyNERBackend.swift
//  osaurus
//
//  TREX native on-device PII NER & token-logit backend implementing
//  `LocalPrivacyNERBackend` across all three Osaurus privacy classifiers:
//    1. `.rampart` (37 MB English BERT WordPiece): 1,500-char line-aligned
//       windowing, `unkFraction < 0.5` filtering, 17 fine-grained types ->
//       7 Osaurus `EntityCategory` categories, fragment drop & coalescing.
//    2. `.aiguard` (633 MB Chinese Qwen3-0.6B 8-bit MLX affine): 800-char
//       line/sentence windowing, 21 Chinese PII types -> Osaurus `EntityCategory`,
//       degenerate-span drop & coalescing.
//    3. `.openAIPrivacyFilter` (2.8 GB BF16 `openai_privacy_filter` GPT-OSS
//       bidirectional MoE): `classifyTokens(text:)` returning exact FP32 logits
//       and native UTF-8 offsets fed directly into Swift `BIOESDecoder` +
//       `viterbi_calibration.json` + `SpanBuilder`.
//
//  Every model load and forward pass is bracketed by
//  `MetalGate.shared.enterPIIDetection()` / `exitPIIDetection()`.
//

#if canImport(TrexLM)

import Foundation
import TrexLM
import os

public actor TrexPrivacyNERBackend: LocalPrivacyNERBackend {
    public static let shared = TrexPrivacyNERBackend()

    public nonisolated let engine: LocalInferenceEngine = .trex

    /// Default Rampart window character cap (under 512 WordPiece tokens).
    public static let rampartWindowCap = 1_500
    /// Default AIguard window character cap (under 512 Qwen3 tokens on CJK).
    public static let aiguardWindowCap = 800
    /// Maximum allowed `[UNK]` fraction on Rampart WordPiece spans.
    public static let rampartMaxUnkFraction: Float = 0.5

    private static let logger = Logger(subsystem: "ai.osaurus", category: "TrexPrivacyNERBackend")

    private struct LoadedClassifier {
        let directory: URL
        let container: TrexLM.ModelContainer
        let openAIBundle: ModelBundle?
    }

    private let gate: MetalGate
    private var loaded: [LocalPrivacyNERModelKind: LoadedClassifier] = [:]
    private var inFlightKinds: [LocalPrivacyNERModelKind: Int] = [:]

    public init() {
        self.gate = .shared
    }

    init(gate: MetalGate) {
        self.gate = gate
    }

    // MARK: - Label mappings (unit-tested)

    /// Maps Rampart's 17 fine-grained entity types onto Osaurus's 7 covered
    /// `EntityCategory` categories (Rampart has no `date` type).
    public nonisolated static func rampartCategory(for rawLabel: String) -> EntityCategory? {
        switch rawLabel {
        case "GIVEN_NAME", "SURNAME":
            return .person
        case "EMAIL":
            return .email
        case "PHONE":
            return .phone
        case "URL":
            return .url
        case "BUILDING_NUMBER", "STREET_NAME", "SECONDARY_ADDRESS",
            "CITY", "STATE", "ZIP_CODE":
            return .address
        case "BANK_ACCOUNT", "ROUTING_NUMBER":
            return .accountNumber
        case "TAX_ID", "GOVERNMENT_ID", "PASSPORT", "DRIVERS_LICENSE":
            return .secret
        default:
            return nil
        }
    }

    /// Maps AIguard's 21 Chinese PII entity types (plus `url` when present)
    /// onto Osaurus's 8 `EntityCategory` categories.
    public nonisolated static func aiguardCategory(for rawLabel: String) -> EntityCategory? {
        switch rawLabel {
        case "name":
            return .person
        case "address":
            return .address
        case "mobile":
            return .phone
        case "email":
            return .email
        case "url":
            return .url
        case "birth_date":
            return .date
        case "bank_card", "credit_card", "insurance_policy",
            "taobao_order", "jd_order", "pdd_order",
            "ems_tracking", "sf_tracking", "yto_tracking",
            "plate_number":
            return .accountNumber
        case "id_card", "passport", "hkmtp_pass",
            "social_security", "drivers_license", "bank_password":
            return .secret
        default:
            return nil
        }
    }

    // MARK: - Windowing helpers (unit-tested)

    /// Line-aligned windowing for Rampart (default 1,500 chars).
    public nonisolated static func rampartWindows(
        of text: String,
        cap: Int = rampartWindowCap
    ) -> [(start: String.Index, text: Substring)] {
        guard text.count > cap else { return [(text.startIndex, text[...])] }
        var result: [(start: String.Index, text: Substring)] = []
        var windowStart = text.startIndex
        var cursor = text.startIndex
        var count = 0
        while cursor < text.endIndex {
            let lineEnd =
                text[cursor...].firstIndex(of: "\n").map { text.index(after: $0) }
                ?? text.endIndex
            let lineLength = text.distance(from: cursor, to: lineEnd)
            if count > 0, count + lineLength > cap {
                result.append((windowStart, text[windowStart ..< cursor]))
                windowStart = cursor
                count = 0
            }
            count += lineLength
            cursor = lineEnd
        }
        if windowStart < text.endIndex {
            result.append((windowStart, text[windowStart ..< text.endIndex]))
        }
        return result
    }

    /// Line- and sentence-aligned windowing for AIguard Chinese prose (default 800 chars).
    public nonisolated static func aiguardWindows(
        of text: String,
        cap: Int = aiguardWindowCap
    ) -> [(start: String.Index, text: Substring)] {
        guard text.count > cap else { return [(text.startIndex, text[...])] }
        var result: [(start: String.Index, text: Substring)] = []
        var windowStart = text.startIndex
        var cursor = text.startIndex
        var count = 0
        let sentenceBreaks: Set<Character> = ["\n", "。", "！", "？", "；", ".", "!", "?"]

        while cursor < text.endIndex {
            let lineEnd =
                text[cursor...].firstIndex(of: "\n").map { text.index(after: $0) }
                ?? text.endIndex
            let lineLen = text.distance(from: cursor, to: lineEnd)
            if lineLen <= cap {
                if count > 0, count + lineLen > cap {
                    result.append((windowStart, text[windowStart ..< cursor]))
                    windowStart = cursor
                    count = 0
                }
                count += lineLen
                cursor = lineEnd
            } else {
                if count > 0 {
                    result.append((windowStart, text[windowStart ..< cursor]))
                    windowStart = cursor
                    count = 0
                }
                var subCursor = cursor
                while subCursor < lineEnd {
                    let remaining = text.distance(from: subCursor, to: lineEnd)
                    if remaining <= cap {
                        result.append((subCursor, text[subCursor ..< lineEnd]))
                        subCursor = lineEnd
                        break
                    }
                    let hardEnd = text.index(subCursor, offsetBy: cap)
                    var splitAt = hardEnd
                    var scan = text.index(before: hardEnd)
                    let minScan = text.index(subCursor, offsetBy: cap / 2)
                    while scan > minScan {
                        if sentenceBreaks.contains(text[scan]) {
                            splitAt = text.index(after: scan)
                            break
                        }
                        scan = text.index(before: scan)
                    }
                    result.append((subCursor, text[subCursor ..< splitAt]))
                    subCursor = splitAt
                }
                windowStart = lineEnd
                cursor = lineEnd
                count = 0
            }
        }
        if windowStart < text.endIndex {
            result.append((windowStart, text[windowStart ..< text.endIndex]))
        }
        return result
    }

    // MARK: - Span conversion, filtering & BIOES decoding (unit-tested)

    /// Filters Rampart `TrexEntitySpan`s by `unkFraction < 0.5`, maps their
    /// 17 fine-grained types to `EntityCategory`, rebases UTF-8/UTF-16 offsets
    /// into `fullText`, coalesces adjacent same-category spans, and drops
    /// single-char / mid-word fragments.
    public nonisolated static func mapRampartEntitySpans(
        _ spans: [TrexEntitySpan],
        in windowText: String,
        windowStart: String.Index? = nil,
        fullText: String? = nil
    ) -> [LocalPrivacyNERSpan] {
        let hostText = fullText ?? windowText
        let baseIndex = windowStart ?? hostText.startIndex
        var raw: [(category: EntityCategory, rawLabel: String, range: Range<String.Index>, score: Float, unkFraction: Float)] = []
        raw.reserveCapacity(spans.count)

        for span in spans {
            guard span.unkFraction < rampartMaxUnkFraction else { continue }
            guard let category = rampartCategory(for: span.entityType) else { continue }
            guard let localRange = stringRange(for: span, in: windowText),
                let rebased = rebaseRange(localRange, from: windowText, onto: baseIndex, in: hostText),
                rebased.lowerBound < rebased.upperBound
            else { continue }
            raw.append((category, span.entityType, rebased, span.score, span.unkFraction))
        }

        let coalesced = coalesce(raw, in: hostText)
        let filtered = dropWordFragments(coalesced, in: hostText)
        return filtered.map { item in
            let lo = hostText.distance(from: hostText.startIndex, to: item.range.lowerBound)
            let hi = hostText.distance(from: hostText.startIndex, to: item.range.upperBound)
            return LocalPrivacyNERSpan(
                category: item.category,
                rawLabel: item.rawLabel,
                characterRange: lo ..< hi,
                confidence: item.score,
                unkFraction: item.unkFraction
            )
        }
    }

    /// Maps AIguard `TrexEntitySpan`s using its 21 Chinese PII types, rebases
    /// offsets, coalesces adjacent same-category spans, and drops degenerate
    /// single-char / mid-word ASCII fragments.
    public nonisolated static func mapAIguardEntitySpans(
        _ spans: [TrexEntitySpan],
        in windowText: String,
        windowStart: String.Index? = nil,
        fullText: String? = nil
    ) -> [LocalPrivacyNERSpan] {
        let hostText = fullText ?? windowText
        let baseIndex = windowStart ?? hostText.startIndex
        var raw: [(category: EntityCategory, rawLabel: String, range: Range<String.Index>, score: Float, unkFraction: Float)] = []
        raw.reserveCapacity(spans.count)

        for span in spans {
            guard let category = aiguardCategory(for: span.entityType) else { continue }
            guard let localRange = stringRange(for: span, in: windowText),
                let rebased = rebaseRange(localRange, from: windowText, onto: baseIndex, in: hostText),
                rebased.lowerBound < rebased.upperBound
            else { continue }
            raw.append((category, span.entityType, rebased, span.score, span.unkFraction))
        }

        let coalesced = coalesce(raw, in: hostText)
        let filtered = dropWordFragments(coalesced, in: hostText)
        return filtered.map { item in
            let lo = hostText.distance(from: hostText.startIndex, to: item.range.lowerBound)
            let hi = hostText.distance(from: hostText.startIndex, to: item.range.upperBound)
            return LocalPrivacyNERSpan(
                category: item.category,
                rawLabel: item.rawLabel,
                characterRange: lo ..< hi,
                confidence: item.score,
                unkFraction: item.unkFraction
            )
        }
    }

    /// Feeds native FP32 `TrexTokenClassification.logits` + UTF-8 byte offsets
    /// directly into Osaurus's existing `BIOESDecoder` (+ `viterbi_calibration.json`
    /// transitions) and `SpanBuilder`.
    public nonisolated static func decodeOpenAIPrivacyTokens(
        _ tokens: [TrexTokenClassification],
        text: String,
        labels: BIOESLabelTable,
        transitions: [[Float]]
    ) -> [Entity] {
        guard !tokens.isEmpty else { return [] }
        let expectedWidth = labels.count
        var logits: [[Float]] = []
        var offsets: [TokenOffset] = []
        logits.reserveCapacity(tokens.count)
        offsets.reserveCapacity(tokens.count)

        for token in tokens {
            guard token.logits.count == expectedWidth else { continue }
            guard token.logits.allSatisfy(\.isFinite) else { continue }
            logits.append(token.logits)
            offsets.append(
                TokenOffset(
                    utf8Start: Int(clamping: token.byteStart),
                    utf8End: Int(clamping: token.byteEnd)
                )
            )
        }
        guard !logits.isEmpty else { return [] }
        let decoder = BIOESDecoder(labels: labels, transitions: transitions)
        let labelIds = decoder.decode(logits: logits)
        return SpanBuilder.entities(
            labelIds: labelIds,
            labels: labels,
            offsets: offsets,
            text: text
        )
    }

    /// Converts `LocalPrivacyNERSpan` character offsets back into `Range<String.Index>`.
    nonisolated static func stringRange(
        for characterRange: Range<Int>,
        in text: String
    ) -> Range<String.Index>? {
        guard characterRange.lowerBound >= 0,
            characterRange.lowerBound < characterRange.upperBound,
            let lo = text.index(text.startIndex, offsetBy: characterRange.lowerBound, limitedBy: text.endIndex),
            let hi = text.index(text.startIndex, offsetBy: characterRange.upperBound, limitedBy: text.endIndex),
            lo < hi
        else { return nil }
        return lo ..< hi
    }

    // MARK: - LocalPrivacyNERBackend

    public func loadIfNeeded(kind: LocalPrivacyNERModelKind, directory: URL) async throws {
        let normalizedDir = directory.standardizedFileURL
        if let existing = loaded[kind], existing.directory == normalizedDir {
            return
        }

        let openAIBundle: ModelBundle?
        if kind == .openAIPrivacyFilter {
            openAIBundle = try ModelLoader.resolve(source: .directory(normalizedDir))
        } else {
            openAIBundle = nil
        }

        try await gate.enterPIIDetection()
        do {
            if let prior = loaded.removeValue(forKey: kind) {
                try? await prior.container.unload()
            }
            let container = try await TrexLM.loadModelContainer(
                from: normalizedDir,
                loadConfiguration: TrexLM.LoadConfiguration(
                    allowDownload: false,
                    loadVision: false,
                    loadAudio: false
                )
            )
            loaded[kind] = LoadedClassifier(
                directory: normalizedDir,
                container: container,
                openAIBundle: openAIBundle
            )
            await gate.exitPIIDetection()
            Self.logger.info("Loaded TREX privacy NER model \(kind.rawValue, privacy: .public) from \(normalizedDir.lastPathComponent, privacy: .public)")
        } catch {
            await gate.exitPIIDetection()
            throw error
        }
    }

    public func isLoaded(kind: LocalPrivacyNERModelKind, directory: URL) async -> Bool {
        guard let existing = loaded[kind] else { return false }
        return existing.directory == directory.standardizedFileURL
    }

    public func detectEntities(
        kind: LocalPrivacyNERModelKind,
        directory: URL,
        text: String
    ) async throws -> [LocalPrivacyNERSpan] {
        guard !text.isEmpty else { return [] }
        try await loadIfNeeded(kind: kind, directory: directory)
        guard let entry = loaded[kind] else { return [] }

        switch kind {
        case .rampart:
            return try await detectWindowedEntities(
                kind: .rampart,
                container: entry.container,
                text: text,
                windows: Self.rampartWindows(of: text),
                filterUnk: true,
                categoryLookup: Self.rampartCategory(for:)
            )
        case .aiguard:
            return try await detectWindowedEntities(
                kind: .aiguard,
                container: entry.container,
                text: text,
                windows: Self.aiguardWindows(of: text),
                filterUnk: false,
                categoryLookup: Self.aiguardCategory(for:)
            )
        case .openAIPrivacyFilter:
            let entities = try await extractOpenAIEntities(directory: directory, text: text)
            return entities.compactMap { entity in
                guard let category = EntityCategory(entity.type) else { return nil }
                let lo = text.distance(from: text.startIndex, to: entity.range.lowerBound)
                let hi = text.distance(from: text.startIndex, to: entity.range.upperBound)
                guard lo < hi else { return nil }
                return LocalPrivacyNERSpan(
                    category: category,
                    rawLabel: entity.type.rawValue,
                    characterRange: lo ..< hi,
                    confidence: nil,
                    unkFraction: 0
                )
            }
        }
    }

    /// Validates OpenAI PrivacyFilter token classifications before BIOES decoding:
    /// non-empty input must emit at least one token, every token must have exact
    /// label width, and every logit must be finite.
    public nonisolated static func validateOpenAITokens(
        _ tokens: [TrexTokenClassification],
        text: String,
        expectedLabelCount: Int
    ) throws {
        if !text.isEmpty && tokens.isEmpty {
            throw PrivacyFilterEngineError.selfTestFailed(
                "TREX returned zero token classifications for non-empty input"
            )
        }
        for token in tokens {
            guard token.logits.count == expectedLabelCount else {
                throw PrivacyFilterEngineError.selfTestFailed(
                    "logit width \(token.logits.count) != expected \(expectedLabelCount)"
                )
            }
            guard token.logits.allSatisfy(\.isFinite) else {
                throw PrivacyFilterEngineError.selfTestFailed("non-finite logit emitted by TREX")
            }
        }
    }

    /// OpenAI PrivacyFilter path preserving exact `Entity` spans (trimmed text +
    /// full token `Range<String.Index>`) via `TrexLM.classifyTokens` ->
    /// Swift `BIOESDecoder` + `viterbi_calibration.json` + `SpanBuilder`.
    public func extractOpenAIEntities(directory: URL, text: String) async throws -> [Entity] {
        guard !text.isEmpty else { return [] }
        try await loadIfNeeded(kind: .openAIPrivacyFilter, directory: directory)
        guard let entry = loaded[.openAIPrivacyFilter],
            let bundle = entry.openAIBundle
        else { return [] }

        inFlightKinds[.openAIPrivacyFilter, default: 0] += 1
        defer {
            let next = (inFlightKinds[.openAIPrivacyFilter] ?? 1) - 1
            inFlightKinds[.openAIPrivacyFilter] = next > 0 ? next : nil
        }

        try await gate.enterPIIDetection()
        let tokens: [TrexTokenClassification]
        do {
            tokens = try await entry.container.classifyTokens(text)
            await gate.exitPIIDetection()
        } catch {
            await gate.exitPIIDetection()
            throw error
        }

        // Validate non-empty, finite, well-shaped logits (parity with PrivacyFilterEngine self-test).
        try Self.validateOpenAITokens(tokens, text: text, expectedLabelCount: bundle.labels.count)

        return Self.decodeOpenAIPrivacyTokens(
            tokens,
            text: text,
            labels: bundle.labels,
            transitions: bundle.transitions
        )
    }

    public func classifyTokenLogits(
        kind: LocalPrivacyNERModelKind,
        directory: URL,
        inputIds: [Int]
    ) async throws -> LocalPrivacyTokenLogits {
        guard !inputIds.isEmpty else { return LocalPrivacyTokenLogits(logits: []) }
        try await loadIfNeeded(kind: kind, directory: directory)
        guard let entry = loaded[kind] else { return LocalPrivacyTokenLogits(logits: []) }

        inFlightKinds[kind, default: 0] += 1
        defer {
            let next = (inFlightKinds[kind] ?? 1) - 1
            inFlightKinds[kind] = next > 0 ? next : nil
        }

        let decodedText = await entry.container.perform { context in
            context.tokenizer.decode(
                tokenIds: inputIds,
                skipSpecialTokens: false
            )
        }
        guard !decodedText.isEmpty else {
            return LocalPrivacyTokenLogits(logits: [], truncatedTokenCount: inputIds.count)
        }

        try await gate.enterPIIDetection()
        let tokens: [TrexTokenClassification]
        do {
            tokens = try await entry.container.classifyTokens(decodedText)
            await gate.exitPIIDetection()
        } catch {
            await gate.exitPIIDetection()
            throw error
        }
        let logits = tokens.map(\.logits)
        return LocalPrivacyTokenLogits(
            logits: logits,
            truncatedTokenCount: max(0, inputIds.count - logits.count)
        )
    }

    /// Unloads every resident TREX privacy NER classifier.
    public func unloadAll() async {
        await unload(kind: nil)
    }

    /// Memory-pressure unload: releases every resident privacy classifier that
    /// is not currently running a forward pass. Returns the unloaded kinds.
    public func unloadIfIdle() async -> [LocalPrivacyNERModelKind] {
        let candidates = loaded.keys.filter { (inFlightKinds[$0] ?? 0) == 0 }
        guard !candidates.isEmpty else { return [] }

        let owner = "trex-pii:memory-pressure"
        await gate.enterModelTeardown(model: owner)
        var unloaded: [LocalPrivacyNERModelKind] = []
        for kind in candidates {
            guard (inFlightKinds[kind] ?? 0) == 0,
                let entry = loaded.removeValue(forKey: kind)
            else { continue }
            try? await entry.container.unload()
            unloaded.append(kind)
        }
        await gate.exitModelTeardown(model: owner)
        return unloaded
    }

    public func unload(kind: LocalPrivacyNERModelKind?) async {
        let targets: [LocalPrivacyNERModelKind]
        if let kind {
            targets = loaded[kind] != nil ? [kind] : []
        } else {
            targets = Array(loaded.keys)
        }
        guard !targets.isEmpty else { return }

        let owner = "trex-pii:\(kind?.rawValue ?? "all")"
        await gate.enterModelTeardown(model: owner)
        for target in targets {
            if let entry = loaded.removeValue(forKey: target) {
                try? await entry.container.unload()
            }
        }
        await gate.exitModelTeardown(model: owner)
    }

    // MARK: - Private helpers

    private func detectWindowedEntities(
        kind: LocalPrivacyNERModelKind,
        container: TrexLM.ModelContainer,
        text: String,
        windows: [(start: String.Index, text: Substring)],
        filterUnk: Bool,
        categoryLookup: (String) -> EntityCategory?
    ) async throws -> [LocalPrivacyNERSpan] {
        inFlightKinds[kind, default: 0] += 1
        defer {
            let next = (inFlightKinds[kind] ?? 1) - 1
            inFlightKinds[kind] = next > 0 ? next : nil
        }
        try await gate.enterPIIDetection()
        var raw: [(category: EntityCategory, rawLabel: String, range: Range<String.Index>, score: Float, unkFraction: Float)] = []
        do {
            for window in windows {
                if Task.isCancelled { break }
                let windowStr = String(window.text)
                let detected = try await container.classifyEntities(windowStr)
                for span in detected {
                    if filterUnk && span.unkFraction >= Self.rampartMaxUnkFraction { continue }
                    guard let category = categoryLookup(span.entityType) else { continue }
                    guard let localRange = Self.stringRange(for: span, in: windowStr),
                        let rebased = Self.rebaseRange(localRange, from: windowStr, onto: window.start, in: text),
                        rebased.lowerBound < rebased.upperBound
                    else { continue }
                    raw.append((category, span.entityType, rebased, span.score, span.unkFraction))
                }
            }
            await gate.exitPIIDetection()
        } catch {
            await gate.exitPIIDetection()
            throw error
        }

        let coalesced = Self.coalesce(raw, in: text)
        let filtered = Self.dropWordFragments(coalesced, in: text)
        return filtered.map { item in
            let lo = text.distance(from: text.startIndex, to: item.range.lowerBound)
            let hi = text.distance(from: text.startIndex, to: item.range.upperBound)
            return LocalPrivacyNERSpan(
                category: item.category,
                rawLabel: item.rawLabel,
                characterRange: lo ..< hi,
                confidence: item.score,
                unkFraction: item.unkFraction
            )
        }
    }

    private nonisolated static func stringRange(
        for span: TrexEntitySpan,
        in text: String
    ) -> Range<String.Index>? {
        let utf8 = text.utf8
        let bStart = Int(clamping: span.byteStart)
        let bEnd = Int(clamping: span.byteEnd)
        if bStart >= 0, bEnd <= utf8.count, bStart < bEnd {
            let lo = utf8.index(utf8.startIndex, offsetBy: bStart)
            let hi = utf8.index(utf8.startIndex, offsetBy: bEnd)
            if let sLo = lo.samePosition(in: text), let sHi = hi.samePosition(in: text), sLo < sHi {
                return sLo ..< sHi
            }
        }
        let utf16 = text.utf16
        let uStart = Int(clamping: span.utf16Start)
        let uEnd = Int(clamping: span.utf16End)
        if uStart >= 0, uEnd <= utf16.count, uStart < uEnd {
            let lo = utf16.index(utf16.startIndex, offsetBy: uStart)
            let hi = utf16.index(utf16.startIndex, offsetBy: uEnd)
            if let sLo = lo.samePosition(in: text), let sHi = hi.samePosition(in: text), sLo < sHi {
                return sLo ..< sHi
            }
        }
        return nil
    }

    private nonisolated static func rebaseRange(
        _ localRange: Range<String.Index>,
        from windowText: String,
        onto windowStart: String.Index,
        in fullText: String
    ) -> Range<String.Index>? {
        let base = fullText.utf8.distance(from: fullText.startIndex, to: windowStart)
        let lower = windowText.utf8.distance(from: windowText.startIndex, to: localRange.lowerBound)
        let upper = windowText.utf8.distance(from: windowText.startIndex, to: localRange.upperBound)
        let utf8 = fullText.utf8
        guard let lo = utf8.index(utf8.startIndex, offsetBy: base + lower, limitedBy: utf8.endIndex),
            let hi = utf8.index(utf8.startIndex, offsetBy: base + upper, limitedBy: utf8.endIndex),
            let sLo = lo.samePosition(in: fullText),
            let sHi = hi.samePosition(in: fullText),
            sLo < sHi
        else { return nil }
        return sLo ..< sHi
    }

    private nonisolated static func coalesce(
        _ spans: [(category: EntityCategory, rawLabel: String, range: Range<String.Index>, score: Float, unkFraction: Float)],
        in text: String
    ) -> [(category: EntityCategory, rawLabel: String, range: Range<String.Index>, score: Float, unkFraction: Float)] {
        let sorted = spans.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var out: [(category: EntityCategory, rawLabel: String, range: Range<String.Index>, score: Float, unkFraction: Float)] = []
        for span in sorted {
            if var last = out.last,
                last.category == span.category,
                last.range.upperBound <= span.range.lowerBound,
                text[last.range.upperBound ..< span.range.lowerBound]
                    .allSatisfy({ $0.isWhitespace || $0.isPunctuation })
            {
                last.range = last.range.lowerBound ..< span.range.upperBound
                last.score = min(last.score, span.score)
                last.unkFraction = max(last.unkFraction, span.unkFraction)
                out[out.count - 1] = last
            } else {
                out.append(span)
            }
        }
        return out
    }

    private nonisolated static func dropWordFragments(
        _ spans: [(category: EntityCategory, rawLabel: String, range: Range<String.Index>, score: Float, unkFraction: Float)],
        in text: String
    ) -> [(category: EntityCategory, rawLabel: String, range: Range<String.Index>, score: Float, unkFraction: Float)] {
        spans.filter { span in
            let slice = text[span.range]
            guard slice.count >= 2 else { return false }
            let first = text[span.range.lowerBound]
            let last = text[text.index(before: span.range.upperBound)]
            if span.range.lowerBound > text.startIndex,
                isSpaceDelimitedWordCharacter(first),
                isSpaceDelimitedWordCharacter(text[text.index(before: span.range.lowerBound)])
            {
                return false
            }
            if span.range.upperBound < text.endIndex,
                isSpaceDelimitedWordCharacter(last),
                isSpaceDelimitedWordCharacter(text[span.range.upperBound])
            {
                return false
            }
            return true
        }
    }

    private nonisolated static func isSpaceDelimitedWordCharacter(_ c: Character) -> Bool {
        guard c.isLetter || c.isNumber else { return false }
        return !c.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .otherLetter
        }
    }
}

#endif
