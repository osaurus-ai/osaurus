//
//  ConfidentialModelPolicyTests.swift
//  osaurus / PrivacyFilter Tests
//
//  Turns that go end-to-end encrypted to an attested enclave use
//  `confidentialModelPolicy` instead of the cloud rules. Relaxed sends
//  everyday personal details as written but still redacts secrets and
//  anything the user's presets or custom rules match.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Confidential model policy")
struct ConfidentialModelPolicyTests {
    private static let email = "dana.reyes@example.com"
    private static let phone = "949-238-0232"
    private static let awsKey = "AKIAIOSFODNN7EXAMPLE"
    private static let text =
        "Email \(email), call \(phone), key \(awsKey), codename Falcon."

    private static func config(_ policy: ConfidentialModelPolicy) -> PrivacyFilterConfiguration {
        var config = PrivacyFilterConfiguration()
        config.enabled = true
        config.aiDetectionEnabled = false
        config.defaultReviewPolicy = .ask
        config.presetRules[PrivacyRulePresets.awsKey.id] = true
        config.customRules = [PrivacyRule(name: "Codename", pattern: #"\bFalcon\b"#, category: .person, kind: .regex)]
        config.confidentialModelPolicy = policy
        return config
    }

    private static func send(confidential: Bool, reviewMode: PrivacyReviewMode) async throws
        -> PrivacyFilterPipeline.OutboundResult
    {
        try await PrivacyFilterPipeline.applyOutboundDetailed(
            messages: [ChatMessage(role: "user", content: text)],
            sessionId: "confidential-\(UUID().uuidString)",
            providerId: UUID(),
            requestSource: .chatUI,
            reviewMode: reviewMode,
            confidential: confidential
        )
    }

    @MainActor
    @Test func relaxed_keepsPersonalDetails_redactsSecretsAndUserRules_withoutReview() async throws {
        let guard_ = await acquirePrivacyStoreSandbox("ConfidentialPolicy-relaxed")
        defer { guard_.release() }
        PrivacyFilterStore.save(Self.config(.relaxed))

        var presentations = 0
        let token = PrivacyReviewService.shared.registerPresenter { _ in presentations += 1 }
        defer { PrivacyReviewService.shared.unregisterPresenter(token) }

        let result = try await Self.send(confidential: true, reviewMode: .interactive)
        let sent = result.messages.first?.content ?? ""
        #expect(presentations == 0)
        #expect(result.filterApplied)
        #expect(sent.contains(Self.email))
        #expect(sent.contains(Self.phone))
        #expect(!sent.contains(Self.awsKey))
        #expect(!sent.contains("Falcon"))
    }

    @MainActor
    @Test func sameAsCloud_filtersLikeAnyCloudModel() async throws {
        let guard_ = await acquirePrivacyStoreSandbox("ConfidentialPolicy-same")
        defer { guard_.release() }
        PrivacyFilterStore.save(Self.config(.sameAsCloud))

        let sent = try await Self.send(confidential: true, reviewMode: .autoScrub).messages.first?.content ?? ""
        #expect(!sent.contains(Self.email))
        #expect(!sent.contains(Self.phone))
        #expect(!sent.contains(Self.awsKey))
    }

    @MainActor
    @Test func off_sendsAsWritten() async throws {
        let guard_ = await acquirePrivacyStoreSandbox("ConfidentialPolicy-off")
        defer { guard_.release() }
        PrivacyFilterStore.save(Self.config(.off))

        let result = try await Self.send(confidential: true, reviewMode: .interactive)
        #expect(!result.filterApplied)
        #expect(result.messages.first?.content == Self.text)
    }

    @MainActor
    @Test func plaintextTurn_ignoresConfidentialPolicy() async throws {
        let guard_ = await acquirePrivacyStoreSandbox("ConfidentialPolicy-plaintext")
        defer { guard_.release() }
        PrivacyFilterStore.save(Self.config(.off))

        let sent = try await Self.send(confidential: false, reviewMode: .autoScrub).messages.first?.content ?? ""
        #expect(!sent.contains(Self.email))
        #expect(!sent.contains(Self.awsKey))
    }

    @Test func newConfig_defaultsToOff() {
        #expect(PrivacyFilterConfiguration().confidentialModelPolicy == .off)
    }

    @Test func missingPolicy_decodesAsOff() throws {
        let decoded = try Self.decode { $0.removeValue(forKey: "confidentialModelPolicy") }
        #expect(decoded.confidentialModelPolicy == .off)
    }

    /// `relaxed` was the default before schema 4, so a stored `relaxed` from
    /// an older file moves to the new default once.
    @Test func preSchema4Relaxed_migratesToOff() throws {
        let decoded = try Self.decode {
            $0["schemaVersion"] = 3
            $0["confidentialModelPolicy"] = "relaxed"
        }
        #expect(decoded.confidentialModelPolicy == .off)
    }

    @Test func preSchema4SameAsCloud_isKept() throws {
        let decoded = try Self.decode {
            $0["schemaVersion"] = 3
            $0["confidentialModelPolicy"] = "sameAsCloud"
        }
        #expect(decoded.confidentialModelPolicy == .sameAsCloud)
    }

    /// A `relaxed` saved at schema 4 is the user's own choice.
    @Test func schema4Relaxed_isKept() throws {
        var config = PrivacyFilterConfiguration()
        config.confidentialModelPolicy = .relaxed
        let decoded = try JSONDecoder().decode(
            PrivacyFilterConfiguration.self, from: JSONEncoder().encode(config))
        #expect(decoded.confidentialModelPolicy == .relaxed)
        #expect(PrivacyFilterConfiguration.currentSchemaVersion == 4)
    }

    private static func decode(_ edit: (inout [String: Any]) -> Void) throws -> PrivacyFilterConfiguration {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PrivacyFilterConfiguration()))
            as! [String: Any]
        edit(&json)
        return try JSONDecoder().decode(
            PrivacyFilterConfiguration.self, from: JSONSerialization.data(withJSONObject: json))
    }
}
