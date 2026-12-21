//
//  LocalDecisionBackend.swift
//  osaurus
//
//  Engine-neutral protocol for System One non-generative decision & bounding-box
//  models (`decide` and `decideBox`).
//

import Foundation

/// Request for a structured System One decision query over state and optional media.
public struct LocalDecisionRequest: Sendable, Equatable {
    public var directory: URL
    public var state: JSONValue
    public var question: JSONValue
    public var images: [URL]
    public var videos: [URL]

    public init(
        directory: URL,
        state: JSONValue,
        question: JSONValue,
        images: [URL] = [],
        videos: [URL] = []
    ) {
        self.directory = directory
        self.state = state
        self.question = question
        self.images = images
        self.videos = videos
    }
}

/// Output of a System One decision evaluation.
public struct LocalDecisionResult: Codable, Sendable, Equatable {
    public var answer: JSONValue
    public var inputTokens: Int
    public var stateTokens: Int
    public var seconds: Double
    public var promptTokensPerSecond: Double

    public init(
        answer: JSONValue,
        inputTokens: Int,
        stateTokens: Int,
        seconds: Double,
        promptTokensPerSecond: Double
    ) {
        self.answer = answer
        self.inputTokens = inputTokens
        self.stateTokens = stateTokens
        self.seconds = seconds
        self.promptTokensPerSecond = promptTokensPerSecond
    }
}

/// Request for a System One spatial bounding-box grounding query.
public struct LocalDecisionBoxRequest: Sendable, Equatable {
    public var directory: URL
    public var state: JSONValue
    public var instructions: String
    public var images: [URL]
    public var videos: [URL]

    public init(
        directory: URL,
        state: JSONValue,
        instructions: String,
        images: [URL] = [],
        videos: [URL] = []
    ) {
        self.directory = directory
        self.state = state
        self.instructions = instructions
        self.images = images
        self.videos = videos
    }
}

/// Output of a System One spatial bounding-box evaluation.
public struct LocalDecisionBoxResult: Codable, Sendable, Equatable {
    public var box: [String: Double]
    public var confidence: Double
    public var inputTokens: Int
    public var stateTokens: Int
    public var seconds: Double

    public init(
        box: [String: Double],
        confidence: Double,
        inputTokens: Int,
        stateTokens: Int,
        seconds: Double
    ) {
        self.box = box
        self.confidence = confidence
        self.inputTokens = inputTokens
        self.stateTokens = stateTokens
        self.seconds = seconds
    }
}

/// Engine seam for System One decision models.
public protocol LocalDecisionBackend: Sendable {
    var engine: LocalInferenceEngine { get }

    /// Evaluates a structured decision question without generative decoding.
    func decide(_ request: LocalDecisionRequest) async throws -> LocalDecisionResult

    /// Evaluates a spatial bounding-box localization query over visual state.
    func decideBox(_ request: LocalDecisionBoxRequest) async throws -> LocalDecisionBoxResult

    /// Drops resident decision weights for `directory` (or all when `nil`).
    func unload(directory: URL?) async
}
