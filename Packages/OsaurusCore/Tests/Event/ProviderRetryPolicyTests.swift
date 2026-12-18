//
//  ProviderRetryPolicyTests.swift
//  OsaurusCoreTests
//
//  An automation turn or delegated child that failed on its provider gets
//  one retry, and only when nothing it did could be repeated by it.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ProviderRetryPolicyTests {
    private static func failure(_ kind: String, retryable: Bool = true) -> NodeRunFailure {
        NodeRunFailure(kind: kind, retryable: retryable, errorType: "RemoteProviderServiceError.x", fixIn: .retry)
    }

    private static let prompt = ChatTurnData(role: .user, content: "Summarize my inbox")

    @Test func retryableProviderFailuresBeforeAnyToolCallRetry() {
        let turns = [Self.prompt, ChatTurnData(role: .assistant, content: "The provider dropped its connection.")]
        for kind in ["provider_disconnected", "provider_rate_limited", "provider_http_5xx", "provider_error"] {
            #expect(ProviderRetryPolicy.shouldRetry(Self.failure(kind), turns: turns), "\(kind)")
        }
        #expect(ProviderRetryPolicy.shouldRetry(Self.failure("provider_disconnected"), turns: []))
    }

    @Test func otherFailuresDoNotRetry() {
        let turns = [Self.prompt]
        #expect(!ProviderRetryPolicy.shouldRetry(nil, turns: turns))
        #expect(!ProviderRetryPolicy.shouldRetry(Self.failure("provider_auth", retryable: false), turns: turns))
        #expect(!ProviderRetryPolicy.shouldRetry(Self.failure("provider_http_5xx", retryable: false), turns: turns))
        #expect(!ProviderRetryPolicy.shouldRetry(Self.failure("step_limit"), turns: turns))
    }

    @Test func aRunThatCalledAToolIsNeverRepeated() {
        let call = ToolCall(
            id: "call_1", type: "function", function: ToolCallFunction(name: "file_write", arguments: "{}"))
        let acted = [Self.prompt, ChatTurnData(role: .assistant, content: "", toolCalls: [call])]
        #expect(!ProviderRetryPolicy.shouldRetry(Self.failure("provider_disconnected"), turns: acted))
        let earlierTurnActed = acted + [Self.prompt]
        #expect(
            ProviderRetryPolicy.madeNoToolCalls(earlierTurnActed),
            "only the turns after the latest prompt belong to this run")
    }
}
