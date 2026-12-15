//
//  SubagentProviderFailureEnvelopeTests.swift
//  osaurusTests
//
//  A provider failure inside a subagent or hidden handoff reaches the
//  parent model with the route classification's `retryable`: a 400
//  validation error is deterministic, so retrying it only loops.
//

import Foundation
import Testing

@testable import OsaurusCore

struct SubagentProviderFailureEnvelopeTests {
    private static func retryable(_ error: Error) throws -> Bool {
        let envelope = SubagentSession.envelope(for: error, tool: "configurator_handoff")
        #expect(ToolEnvelope.isError(envelope))
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(envelope.utf8)) as? [String: Any])
        return try #require(object["retryable"] as? Bool)
    }

    @Test func http400InvalidRequest_isNotRetryable() throws {
        let error = RemoteProviderServiceError.requestFailed(
            "HTTP 400: Invalid 'prompt_cache_key': string too long. Expected a string with maximum length 64, "
                + "but got a string with length 81 instead.")
        #expect(try !Self.retryable(error))
        let envelope = SubagentSession.envelope(for: error, tool: "configurator_handoff")
        #expect(ToolEnvelope.failureMessage(envelope).contains("prompt_cache_key"))
    }

    @Test func http5xxAndRateLimits_stayRetryable() throws {
        #expect(try Self.retryable(RemoteProviderServiceError.requestFailed("HTTP 503: Service Unavailable")))
        #expect(try Self.retryable(RemoteProviderServiceError.rateLimited(retryAfter: nil, statusCode: 429)))
        #expect(try Self.retryable(RemoteProviderServiceError.streamingError("connection reset")))
    }
}
