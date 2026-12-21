//
//  LocalPrivacyNERBackend.swift
//  osaurus
//
//  Engine-neutral protocol for on-device PII / privacy token classifiers:
//  Rampart (English BERT NER), AIguard (Chinese Qwen3-0.6B NER), and the
//  OpenAI PrivacyFilter MoE token-logit classifier.
//

import Foundation

/// Supported on-device privacy classifier model families.
public enum LocalPrivacyNERModelKind: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case rampart
    case aiguard
    case openAIPrivacyFilter
}

/// A detected entity span returned in character offsets relative to the input string.
public struct LocalPrivacyNERSpan: Sendable, Equatable {
    /// Mapped Osaurus `EntityCategory`, or `nil` when the model emitted an unmapped tag.
    public var category: EntityCategory?
    /// Raw model label string (e.g. `"PERSON"`, `"EMAIL"`, `"ID_CARD"`).
    public var rawLabel: String
    /// Half-open `Character` offset range within the input string.
    public var characterRange: Range<Int>
    public var confidence: Float?
    /// Fraction of constituent tokens mapped to `[UNK]` (used to filter unreadable scripts).
    public var unkFraction: Float

    public init(
        category: EntityCategory?,
        rawLabel: String,
        characterRange: Range<Int>,
        confidence: Float? = nil,
        unkFraction: Float = 0
    ) {
        self.category = category
        self.rawLabel = rawLabel
        self.characterRange = characterRange
        self.confidence = confidence
        self.unkFraction = unkFraction
    }
}

/// Per-token emission logits `[seqLen][numLabels]` for sequence-labeling models
/// such as the OpenAI PrivacyFilter MoE classifier.
public struct LocalPrivacyTokenLogits: Sendable, Equatable {
    public var logits: [[Float]]
    public var truncatedTokenCount: Int

    public init(logits: [[Float]], truncatedTokenCount: Int = 0) {
        self.logits = logits
        self.truncatedTokenCount = truncatedTokenCount
    }
}

/// Engine seam for local privacy NER and token-logit classification models.
public protocol LocalPrivacyNERBackend: Sendable {
    var engine: LocalInferenceEngine { get }

    /// Loads the classifier bundle if not already resident.
    func loadIfNeeded(kind: LocalPrivacyNERModelKind, directory: URL) async throws

    /// Whether the given classifier bundle is currently resident.
    func isLoaded(kind: LocalPrivacyNERModelKind, directory: URL) async -> Bool

    /// Runs entity detection over `text` (Rampart / AIguard span classifiers).
    func detectEntities(
        kind: LocalPrivacyNERModelKind,
        directory: URL,
        text: String
    ) async throws -> [LocalPrivacyNERSpan]

    /// Runs token-level logit classification over `inputIds` (OpenAI PrivacyFilter).
    func classifyTokenLogits(
        kind: LocalPrivacyNERModelKind,
        directory: URL,
        inputIds: [Int]
    ) async throws -> LocalPrivacyTokenLogits

    /// Unloads one privacy model family (or all resident privacy models when `nil`).
    func unload(kind: LocalPrivacyNERModelKind?) async
}
