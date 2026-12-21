//
//  LocalEmbeddingBackend.swift
//  osaurus
//
//  Engine-neutral protocol and request/result types for local transformer
//  embeddings (batch embedding with asymmetric role, pooling, and Matryoshka
//  dimension support).
//

import Foundation

/// Engine-neutral batch embedding request.
public struct LocalEmbeddingRequest: Sendable, Equatable {
    public var modelId: String
    public var directory: URL
    public var texts: [String]
    public var role: EmbeddingRole
    public var pooling: EmbeddingPooling
    /// Target vector dimension (e.g. Matryoshka truncation); `nil` keeps the
    /// model's native hidden size.
    public var dimensions: Int?
    public var maxSequenceLength: Int?
    public var normalize: Bool

    public init(
        modelId: String,
        directory: URL,
        texts: [String],
        role: EmbeddingRole = .raw,
        pooling: EmbeddingPooling = .mean,
        dimensions: Int? = nil,
        maxSequenceLength: Int? = nil,
        normalize: Bool = true
    ) {
        self.modelId = modelId
        self.directory = directory
        self.texts = texts
        self.role = role
        self.pooling = pooling
        self.dimensions = dimensions
        self.maxSequenceLength = maxSequenceLength
        self.normalize = normalize
    }
}

/// Engine-neutral batch embedding output.
public struct LocalEmbeddingBatchResult: Sendable, Equatable {
    public var embeddings: [[Float]]
    public var dimension: Int
    public var promptTokenCount: Int?

    public init(embeddings: [[Float]], dimension: Int, promptTokenCount: Int? = nil) {
        self.embeddings = embeddings
        self.dimension = dimension
        self.promptTokenCount = promptTokenCount
    }
}

/// Engine seam for local embedding models.
public protocol LocalEmbeddingBackend: Sendable {
    var engine: LocalInferenceEngine { get }

    /// Embeds a batch of inputs with the requested role, pooling, and dimension.
    func embed(_ request: LocalEmbeddingRequest) async throws -> LocalEmbeddingBatchResult

    /// Unloads a specific embedding model (or all resident embedders when `nil`).
    func unload(modelId: String?) async
}
