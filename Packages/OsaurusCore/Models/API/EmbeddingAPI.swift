//
//  EmbeddingAPI.swift
//  osaurus
//
//  Request/response models for embedding and rerank endpoints.
//  Supports OpenAI (/v1/embeddings), Ollama (/api/embed, /api/embeddings),
//  and /v1/rerank formats.
//

import Foundation

// MARK: - Shared Input Type

/// Decodes both `"single string"` and `["array", "of", "strings"]` from JSON.
enum EmbeddingInput: Codable, Sendable, Equatable {
    case single(String)
    case multiple([String])

    var texts: [String] {
        switch self {
        case .single(let s): [s]
        case .multiple(let a): a
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .single(str)
        } else if let arr = try? container.decode([String].self) {
            self = .multiple(arr)
        } else {
            throw DecodingError.typeMismatch(
                EmbeddingInput.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Expected a string or array of strings")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .single(let s): try container.encode(s)
        case .multiple(let a): try container.encode(a)
        }
    }
}

// MARK: - Encoding Format & Vector Representation

enum EmbeddingEncodingFormat: String, Sendable, Equatable {
    case float
    case base64

    /// Validates OpenAI `encoding_format`: accepts `nil`, `"float"`, or `"base64"`.
    static func parse(_ raw: String?) -> EmbeddingEncodingFormat? {
        guard let raw else { return .float }
        switch raw {
        case "float": return .float
        case "base64": return .base64
        default: return nil
        }
    }
}

enum EmbeddingDimensionsError: Error, LocalizedError, Equatable {
    case nonPositive(Int)
    case exceedsModelDimension(requested: Int, available: Int)

    var errorDescription: String? {
        switch self {
        case .nonPositive(let value):
            return "Invalid 'dimensions' value (\(value)): must be a positive integer (>= 1)."
        case .exceedsModelDimension(let requested, let available):
            return "Requested 'dimensions' (\(requested)) exceeds embedding vector dimension (\(available))."
        }
    }
}

/// Wire representation of an embedding vector for `/v1/embeddings`:
/// either a JSON float array (`encoding_format: "float"`) or IEEE-754 float32
/// little-endian bytes encoded as base64 (`encoding_format: "base64"`).
enum EmbeddingVector: Codable, Sendable, Equatable {
    case float([Float])
    case base64(String)

    /// Encodes IEEE-754 float32 values as little-endian bytes and base64-encodes them.
    static func encodeBase64(_ values: [Float]) -> String {
        var bytes = Data(capacity: values.count * MemoryLayout<UInt32>.size)
        for value in values {
            var le = value.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
        }
        return bytes.base64EncodedString()
    }

    /// Decodes a base64 string of IEEE-754 little-endian float32 bytes back into `[Float]`.
    static func decodeBase64(_ encoded: String) -> [Float]? {
        guard let data = Data(base64Encoded: encoded),
            data.count % MemoryLayout<UInt32>.size == 0
        else { return nil }
        let count = data.count / MemoryLayout<UInt32>.size
        var result: [Float] = []
        result.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            for i in 0 ..< count {
                let offset = i * MemoryLayout<UInt32>.size
                let b0 = UInt32(raw[offset])
                let b1 = UInt32(raw[offset + 1]) << 8
                let b2 = UInt32(raw[offset + 2]) << 16
                let b3 = UInt32(raw[offset + 3]) << 24
                result.append(Float(bitPattern: b0 | b1 | b2 | b3))
            }
        }
        return result
    }

    /// Returns float values directly or by decoding the base64 payload.
    var floatValues: [Float]? {
        switch self {
        case .float(let values): return values
        case .base64(let encoded): return Self.decodeBase64(encoded)
        }
    }

    /// Truncates and L2-renormalizes a single vector when `dimensions < vector.count`.
    /// Passes through unchanged when `dimensions == vector.count`.
    static func project(_ vector: [Float], dimensions: Int) throws -> [Float] {
        guard dimensions >= 1 else {
            throw EmbeddingDimensionsError.nonPositive(dimensions)
        }
        guard dimensions <= vector.count else {
            throw EmbeddingDimensionsError.exceedsModelDimension(
                requested: dimensions,
                available: vector.count
            )
        }
        if dimensions == vector.count {
            return vector
        }
        let truncated = Array(vector.prefix(dimensions))
        var sumSquares: Double = 0
        for value in truncated {
            let d = Double(value)
            sumSquares += d * d
        }
        let norm = sqrt(sumSquares)
        guard norm > 0, norm.isFinite else {
            return truncated
        }
        let scale = Float(1.0 / norm)
        return truncated.map { $0 * scale }
    }

    /// Applies optional `dimensions` projection across a batch of vectors.
    static func project(_ vectors: [[Float]], dimensions: Int?) throws -> [[Float]] {
        guard let dimensions else { return vectors }
        guard dimensions >= 1 else {
            throw EmbeddingDimensionsError.nonPositive(dimensions)
        }
        return try vectors.map { try project($0, dimensions: dimensions) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let floats = try? container.decode([Float].self) {
            self = .float(floats)
        } else if let encoded = try? container.decode(String.self) {
            self = .base64(encoded)
        } else {
            throw DecodingError.typeMismatch(
                EmbeddingVector.self,
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected a float array or base64-encoded string"
                )
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .float(let floats): try container.encode(floats)
        case .base64(let encoded): try container.encode(encoded)
        }
    }
}

// MARK: - Shared Request

/// Request shape for OpenAI (`/v1/embeddings`) and Ollama batch (`/api/embed`).
struct EmbeddingRequest: Codable, Sendable {
    let model: String
    let input: EmbeddingInput
    let encoding_format: String?
    let dimensions: Int?

    init(
        model: String,
        input: EmbeddingInput,
        encoding_format: String? = nil,
        dimensions: Int? = nil
    ) {
        self.model = model
        self.input = input
        self.encoding_format = encoding_format
        self.dimensions = dimensions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decode(String.self, forKey: .model)
        input = try c.decode(EmbeddingInput.self, forKey: .input)
        encoding_format = try c.decodeIfPresent(String.self, forKey: .encoding_format)
        dimensions = try c.decodeIfPresent(Int.self, forKey: .dimensions)
    }
}

// MARK: - OpenAI Response (/v1/embeddings)

struct OpenAIEmbeddingResponse: Codable, Sendable {
    let object: String
    let data: [OpenAIEmbeddingObject]
    let model: String
    let usage: OpenAIEmbeddingUsage

    init(data: [OpenAIEmbeddingObject], model: String, usage: OpenAIEmbeddingUsage) {
        self.object = "list"
        self.data = data
        self.model = model
        self.usage = usage
    }
}

struct OpenAIEmbeddingObject: Codable, Sendable, Equatable {
    let object: String
    let embedding: EmbeddingVector
    let index: Int

    init(embedding: EmbeddingVector, index: Int) {
        self.object = "embedding"
        self.embedding = embedding
        self.index = index
    }

    init(embedding: [Float], index: Int, encodingFormat: EmbeddingEncodingFormat = .float) {
        self.object = "embedding"
        switch encodingFormat {
        case .float:
            self.embedding = .float(embedding)
        case .base64:
            self.embedding = .base64(EmbeddingVector.encodeBase64(embedding))
        }
        self.index = index
    }
}

struct OpenAIEmbeddingUsage: Codable, Sendable {
    let prompt_tokens: Int
    let total_tokens: Int
}

// MARK: - Ollama Responses (/api/embed & legacy /api/embeddings)

struct OllamaEmbedResponse: Codable, Sendable {
    let model: String
    let embeddings: [[Float]]
}

/// Legacy Ollama `/api/embeddings` request accepting `prompt` (and tolerating `input`).
struct OllamaLegacyEmbeddingRequest: Codable, Sendable {
    let model: String
    let prompt: String?
    let input: EmbeddingInput?
    let dimensions: Int?

    /// Resolves the single text input for legacy `/api/embeddings`.
    /// Returns `nil` when neither `prompt` nor a single-element `input` is provided.
    func resolvedPromptText() -> String? {
        if let prompt {
            return prompt
        }
        if let input {
            let texts = input.texts
            if texts.count == 1 {
                return texts[0]
            }
        }
        return nil
    }
}

/// Legacy Ollama `/api/embeddings` flat response (`{"embedding": [Float]}`).
struct OllamaLegacyEmbeddingResponse: Codable, Sendable, Equatable {
    let embedding: [Float]
}

// MARK: - Rerank API (/v1/rerank)

/// Document entry accepted by `/v1/rerank`: either a non-empty string
/// or a JSON object containing a non-empty `"text"` string.
enum RerankDocumentInput: Codable, Sendable, Equatable {
    case text(String)
    case object(text: String)

    var text: String {
        switch self {
        case .text(let value), .object(let value):
            return value
        }
    }

    private enum CodingKeys: String, CodingKey {
        case text
    }

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let str = try? single.decode(String.self) {
            guard !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DecodingError.dataCorruptedError(
                    in: single,
                    debugDescription: "Document string must be non-empty"
                )
            }
            self = .text(str)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let text = try container.decode(String.self, forKey: .text)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .text,
                in: container,
                debugDescription: "Document object 'text' must be a non-empty string"
            )
        }
        self = .object(text: text)
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .text(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .object(let value):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(value, forKey: .text)
        }
    }
}

struct RerankValidationError: Error, LocalizedError, Equatable {
    let param: String?
    let message: String

    var errorDescription: String? { message }
}

struct RerankRequestDTO: Codable, Sendable, Equatable {
    let model: String
    let query: String
    let documents: [RerankDocumentInput]
    let top_n: Int?
    let return_documents: Bool?

    /// Decodes and strictly validates a `/v1/rerank` JSON payload.
    static func decodeAndValidate(from data: Data) throws -> RerankRequestDTO {
        guard
            let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw RerankValidationError(param: nil, message: "Invalid JSON request body")
        }

        guard let rawModel = rawObject["model"] as? String,
            !rawModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw RerankValidationError(param: "model", message: "Field 'model' must be a non-empty string")
        }

        guard let rawQuery = rawObject["query"] as? String,
            !rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw RerankValidationError(param: "query", message: "Field 'query' must be a non-empty string")
        }

        guard let rawDocuments = rawObject["documents"] as? [Any] else {
            throw RerankValidationError(
                param: "documents",
                message: "Field 'documents' is required and must be a non-empty array"
            )
        }
        guard !rawDocuments.isEmpty else {
            throw RerankValidationError(
                param: "documents",
                message: "Field 'documents' must be a non-empty array"
            )
        }

        var validatedDocuments: [RerankDocumentInput] = []
        validatedDocuments.reserveCapacity(rawDocuments.count)
        for (index, item) in rawDocuments.enumerated() {
            if let str = item as? String {
                guard !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw RerankValidationError(
                        param: "documents",
                        message: "Document at index \(index) must be a non-empty string"
                    )
                }
                validatedDocuments.append(.text(str))
            } else if let obj = item as? [String: Any],
                let text = obj["text"] as? String,
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                validatedDocuments.append(.object(text: text))
            } else {
                throw RerankValidationError(
                    param: "documents",
                    message: "Document at index \(index) must be a non-empty string or an object with a non-empty 'text' string"
                )
            }
        }

        var validatedTopN: Int? = nil
        if let rawTopN = rawObject["top_n"], !(rawTopN is NSNull) {
            // Reject booleans (NSNumber bridges Bool to Int in Foundation) and floats.
            guard let num = rawTopN as? NSNumber,
                CFGetTypeID(num) != CFBooleanGetTypeID()
            else {
                throw RerankValidationError(param: "top_n", message: "Field 'top_n' must be a positive integer")
            }
            let doubleVal = num.doubleValue
            guard doubleVal.isFinite, doubleVal.rounded(.towardZero) == doubleVal,
                let intVal = Int(exactly: doubleVal), intVal > 0
            else {
                throw RerankValidationError(param: "top_n", message: "Field 'top_n' must be a positive integer")
            }
            validatedTopN = intVal
        }

        var validatedReturnDocs: Bool? = nil
        if let rawReturn = rawObject["return_documents"], !(rawReturn is NSNull) {
            guard let num = rawReturn as? NSNumber,
                CFGetTypeID(num) == CFBooleanGetTypeID()
            else {
                throw RerankValidationError(
                    param: "return_documents",
                    message: "Field 'return_documents' must be a boolean"
                )
            }
            validatedReturnDocs = num.boolValue
        }

        return RerankRequestDTO(
            model: rawModel.trimmingCharacters(in: .whitespacesAndNewlines),
            query: rawQuery,
            documents: validatedDocuments,
            top_n: validatedTopN,
            return_documents: validatedReturnDocs
        )
    }
}

struct RerankResultDocument: Codable, Sendable, Equatable {
    let text: String
}

struct RerankResultItem: Codable, Sendable, Equatable {
    let index: Int
    let relevance_score: Double
    let document: RerankResultDocument?
}

struct RerankUsage: Codable, Sendable, Equatable {
    let total_tokens: Int
}

struct RerankResponseDTO: Codable, Sendable, Equatable {
    let id: String
    let model: String
    let results: [RerankResultItem]
    let usage: RerankUsage

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        let count = min(a.count, b.count)
        guard count > 0 else { return 0 }
        var dot: Double = 0
        var normA: Double = 0
        var normB: Double = 0
        for i in 0 ..< count {
            let va = Double(a[i])
            let vb = Double(b[i])
            dot += va * vb
            normA += va * va
            normB += vb * vb
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 0, denom.isFinite else { return 0 }
        let score = dot / denom
        return score.isFinite ? score : 0
    }

    static func rankByCosineSimilarity(
        queryVector: [Float],
        documentVectors: [[Float]],
        documents: [RerankDocumentInput],
        topN: Int?,
        returnDocuments: Bool
    ) -> [RerankResultItem] {
        var scored: [RerankResultItem] = []
        scored.reserveCapacity(min(documentVectors.count, documents.count))
        for index in 0 ..< min(documentVectors.count, documents.count) {
            let score = cosineSimilarity(queryVector, documentVectors[index])
            scored.append(
                RerankResultItem(
                    index: index,
                    relevance_score: score,
                    document: returnDocuments ? RerankResultDocument(text: documents[index].text) : nil
                )
            )
        }
        scored.sort { lhs, rhs in
            if lhs.relevance_score != rhs.relevance_score {
                return lhs.relevance_score > rhs.relevance_score
            }
            return lhs.index < rhs.index
        }
        if let topN {
            return Array(scored.prefix(topN))
        }
        return scored
    }
}
