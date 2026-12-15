//
//  AIguardPrivacyDetector.swift
//  osaurus / PrivacyFilter
//
//  On-device Chinese PII NER backend powered by `AIguardPII` (Qwen3-0.6B
//  fine-tuned on 21 Chinese PII entity types, Apache 2.0). Produces the same
//  model-span shape the pipeline consumes via `PrivacyFilterEngine.modelSpans`:
//  `[(category: EntityCategory, range: Range<String.Index>)]`.
//
//  Both the load (`AIguardPII(directory:)` evals weights) and every windowed
//  `detect` forward pass are MLX GPU producers on the shared Metal device, so
//  they bracket their work with `MetalGate.shared.enterPIIDetection()` /
//  `exitPIIDetection()` to avoid racing concurrent generation.
//

import AIguardPII
import Foundation

actor AIguardPrivacyDetector {
    private var model: AIguardPII?
    private var loadedDirectory: URL?

    /// Load the model from a bundle directory containing `model.safetensors`,
    /// `config.json`, and tokenizer files. No-op when already loaded from the
    /// same directory.
    func loadIfNeeded(bundle directory: URL) async throws {
        if let loadedDirectory, loadedDirectory == directory, model != nil { return }
        try await MetalGate.shared.enterPIIDetection()
        do {
            model = try AIguardPII(directory: directory)
            await MetalGate.shared.exitPIIDetection()
        } catch {
            await MetalGate.shared.exitPIIDetection()
            throw error
        }
        loadedDirectory = directory
    }

    var isLoaded: Bool { model != nil }

    /// Model NER spans mapped into the pipeline's `EntityCategory` space.
    /// Returns `[]` when the model isn't loaded.
    func modelSpans(in text: String) async -> [(category: EntityCategory, range: Range<String.Index>)] {
        guard !text.isEmpty, let model else { return [] }
        do {
            try await MetalGate.shared.enterPIIDetection()
        } catch {
            return []
        }

        // Windowed inference: AIguard was trained/evaluated at max_length=512
        // tokens. Chinese text averages ~1.5–2 chars/token, so 800-character
        // line-aligned windows stay safely under 512 tokens while preserving
        // full coverage on long documents.
        var raw: [(category: EntityCategory, range: Range<String.Index>)] = []
        for window in Self.windows(of: text) {
            if Task.isCancelled { break }
            let detected = model.detect(String(window.text))
            for span in detected {
                guard let category = Self.category(for: span.type) else { continue }
                guard
                    let lo = text.index(
                        window.start,
                        offsetBy: span.range.lowerBound,
                        limitedBy: text.endIndex
                    ),
                    let hi = text.index(
                        window.start,
                        offsetBy: span.range.upperBound,
                        limitedBy: text.endIndex
                    ),
                    lo < hi
                else { continue }
                raw.append((category, lo ..< hi))
            }
        }
        await MetalGate.shared.exitPIIDetection()
        return Self.dropDegenerateSpans(Self.coalesce(raw, in: text), in: text)
    }

    /// Drop empty, single-character, or mid-word ASCII fragment spans so global
    /// substring substitution can never corrupt unrelated prose.
    static func dropDegenerateSpans(
        _ spans: [(category: EntityCategory, range: Range<String.Index>)],
        in text: String
    ) -> [(category: EntityCategory, range: Range<String.Index>)] {
        spans.filter { span in
            let sub = text[span.range]
            guard sub.count >= 2 else { return false }
            let first = sub[sub.startIndex]
            let last = sub[sub.index(before: sub.endIndex)]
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

    private static func isSpaceDelimitedWordCharacter(_ c: Character) -> Bool {
        guard c.isLetter || c.isNumber else { return false }
        return !c.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .otherLetter
        }
    }

    /// Split `text` into line-aligned (and, for long single-line Chinese
    /// paragraphs, sentence-aligned) windows of at most ~`cap` characters so
    /// each window stays under AIguard's 512-token context cap.
    static func windows(
        of text: String,
        cap: Int = 800
    ) -> [(start: String.Index, text: Substring)] {
        guard text.count > cap else { return [(text.startIndex, text[...])] }
        var result: [(start: String.Index, text: Substring)] = []
        var windowStart = text.startIndex
        var cursor = text.startIndex
        var count = 0

        let sentenceBreaks: Set<Character> = ["\n", "。", "！", "？", "；", ".", "!", "?"]

        while cursor < text.endIndex {
            // Prefer newline boundaries; fall back to sentence punctuation or
            // `cap` when a single paragraph has no newlines.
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
                // Flush any accumulated lines first, then split the oversized
                // paragraph cleanly at the last sentence boundary before `cap`.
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

    /// Merge adjacent spans of the same category separated only by whitespace
    /// or connector punctuation into a single span.
    static func coalesce(
        _ spans: [(category: EntityCategory, range: Range<String.Index>)],
        in text: String
    ) -> [(category: EntityCategory, range: Range<String.Index>)] {
        let sorted = spans.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var out: [(category: EntityCategory, range: Range<String.Index>)] = []
        for span in sorted {
            if var last = out.last,
                last.category == span.category,
                last.range.upperBound <= span.range.lowerBound,
                text[last.range.upperBound ..< span.range.lowerBound]
                    .allSatisfy({ $0.isWhitespace || $0.isPunctuation })
            {
                last.range = last.range.lowerBound ..< span.range.upperBound
                out[out.count - 1] = last
            } else {
                out.append(span)
            }
        }
        return out
    }

    /// Map AIguard's 21 Chinese PII entity types onto the 8 pipeline categories.
    static func category(for aiguardType: String) -> EntityCategory? {
        switch aiguardType {
        case "name":
            return .person
        case "address":
            return .address
        case "mobile":
            return .phone
        case "email":
            return .email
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
}
