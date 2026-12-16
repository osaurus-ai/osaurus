import Foundation
import Testing

@testable import OsaurusCore

@Suite("Mail read privacy", .serialized)
@MainActor
struct MailReadPrivacyTests {
    private let link = "https://x.example/unsub?email=jane@acme.com"

    private func sandbox(neverRedact: [NeverRedactEntry] = []) async -> PrivacyStoreSandboxGuard {
        let guard_ = await acquirePrivacyStoreSandbox("MailReadPrivacy")
        var config = PrivacyFilterConfiguration()
        config.enabled = true
        config.aiDetectionEnabled = false
        config.toolResultPolicy = .ask
        config.neverRedact = neverRedact
        PrivacyFilterStore.save(config)
        return guard_
    }

    // Use the actual tool and envelope encoder, without accessing a mailbox.
    private func mail(_ body: String) async throws -> [ChatMessage] {
        let service = FakeMailService()
        service.readBody = body
        let tool = MailReadTool(service: service)
        let args = #"{"id":"1"}"#
        let result = try await tool.execute(argumentsJSON: args)
        let call = ToolCall(id: "read", type: "function", function: ToolCallFunction(name: tool.name, arguments: args))
        return [
            ChatMessage(role: "assistant", content: nil, tool_calls: [call], tool_call_id: nil),
            ChatMessage(role: "tool", content: result, tool_calls: nil, tool_call_id: call.id),
        ]
    }

    private func boundaryMail(earlier: String) async throws -> [ChatMessage] {
        let prefix = "From: \(earlier) "
        let probe = try await mail(prefix)
        let payload = try #require(probe.last?.content)
        let start = try #require(payload.range(of: prefix)?.upperBound)
        // The first window ends just after '@'. Neither fragment is an email.
        let padding = 8_000 - payload.distance(from: payload.startIndex, to: start) - " jane@".count
        let messages = try await mail(prefix + String(repeating: "x", count: padding) + " jane@acme.com end")
        let atCut = messages.last?.content?.prefix(8_000).hasSuffix(" jane@")
        try #require(atCut == true)
        return messages
    }

    @Test func shiftedCutDoesNotBlockSend() async throws {
        let guard_ = await sandbox()
        defer { guard_.release() }
        let messages = try await boundaryMail(earlier: "newsletter-editor@example.com")
        let (out, _) = try await PrivacyFilterPipeline.applyOutbound(
            messages: messages, sessionId: UUID().uuidString, providerId: UUID(), reviewMode: .autoScrub)
        let remaining = out.last?.content?.filter { $0 == "@" }.count
        #expect(remaining == 0)
    }

    @Test func stillStraddlingCutDoesNotSilentlyLeak() async throws {
        let guard_ = await sandbox()
        defer { guard_.release() }
        // One character longer than [EMAIL_1]: the second cut falls just after the first domain letter.
        let messages = try await boundaryMail(earlier: "a@acme.com")
        let (out, _) = try await PrivacyFilterPipeline.applyOutbound(
            messages: messages, sessionId: UUID().uuidString, providerId: UUID(), reviewMode: .autoScrub)
        let remaining = out.last?.content?.filter { $0 == "@" }.count
        #expect(remaining == 0)
    }

    @Test func urlCategoryExemptionDoesNotExemptNestedEmail() async throws {
        let guard_ = await sandbox()
        defer { guard_.release() }
        let sid = UUID().uuidString
        await SessionRedactionStore.shared.setCategoryDecision(sid, .url, .neverRedact)
        let messages = try await mail(String(repeating: "newsletter ", count: 900) + link)
        let (out, _) = try await PrivacyFilterPipeline.applyOutbound(
            messages: messages, sessionId: sid, providerId: UUID(), reviewMode: .autoScrub)
        let redacted = out.last?.content?.contains("unsub?email=[EMAIL_")
        #expect(redacted == true)
    }

    @Test func skippedURLStillReviewsNestedEmailAndRespectsSessionSkip() async throws {
        let guard_ = await sandbox()
        defer { guard_.release() }
        let sid = UUID().uuidString
        var sheets = 0
        let token = PrivacyReviewService.shared.registerPresenter { state in
            sheets += 1
            #expect(state.entities.filter { $0.category == .email }.count == 3)
            for entity in state.entities where entity.category == .url {
                state.setApproval(entity, to: false)
            }
            state.confirm()
        }
        defer { PrivacyReviewService.shared.unregisterPresenter(token) }
        let messages = try await mail(link)
        for _ in 0 ..< 2 {
            let (out, _) = try await PrivacyFilterPipeline.applyOutbound(
                messages: messages, sessionId: sid, providerId: UUID(), requestSource: .chatUI)
            let redacted = out.last?.content?.contains("unsub?email=[EMAIL_")
            #expect(redacted == true)
        }
        #expect(sheets == 1)
    }

    @Test func leakCheckSeesNestedEvenWhenOuterIsIgnored() {
        let counts = PrivacyFilterPipeline.scanForLeaks(
            in: [ChatMessage(role: "tool", content: link)], ruleset: .allBuiltins(), ignoreOriginals: [link])
        #expect(counts == [.email: 1])
    }

    @Test func exactNeverRedactURLDoesNotCoverItsParametersOrAnotherURL() async throws {
        let url = link + "&phone=949-238-0232&card=4111111111111111"
        let guard_ = await sandbox(neverRedact: [NeverRedactEntry(kind: .value, text: url)])
        defer { guard_.release() }
        let messages = try await mail(url + " " + url + "&other=1")
        let (out, _) = try await PrivacyFilterPipeline.applyOutbound(
            messages: messages, sessionId: UUID().uuidString, providerId: UUID(), reviewMode: .autoScrub)
        let redacted = out.last?.content?.contains("unsub?email=[EMAIL_") == true
            && out.last?.content?.contains("&phone=[PHONE_1]&card=[ACCT_1] [URL_") == true
        #expect(redacted)
    }

    @Test func classifierWindowsRespectWordsAndCapWithoutLosingText() {
        let text = String(repeating: "字 ", count: 3_998) + "contact@example.org\n" + String(repeating: "x", count: 16_013)
        let windows = PrivacyFilterEngine.modelWindows(in: text[...])
        let intact = windows.map { text[$0] }.joined() == text
        let wholeEmail = windows.contains { text[$0].contains("contact@example.org") }
        #expect(intact && wholeEmail)
        #expect(windows.allSatisfy { !$0.isEmpty && text[$0].count <= 8_000 })
    }

    @Test func randomLongFieldsAgreeWithLeakScan() async throws {
        let guard_ = await sandbox()
        defer { guard_.release() }
        var seed: UInt64 = 0xCB42
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int((seed >> 32) % UInt64(bound))
        }
        for iteration in 0 ..< 24 {
            let cap = 8_000
            var text = ""
            var expected = Set<String>()
            for window in 1 ... (2 + next(3)) {
                let address = "contact\(window)@example.org"
                expected.insert(address)
                let end = window * cap
                let offset = window.isMultiple(of: 2) ? end - 100 - next(7_600) : end - 1 - next(address.count - 1)
                let filler = ["abc ", "邮件 ", "note\n", "🌳 "][next(4)]
                text += String(repeating: filler, count: (offset - text.count - 1) / filler.count)
                text += String(repeating: " ", count: offset - text.count) + address + " "
            }
            let messages = [ChatMessage(role: "tool", content: text)]
            var rescanned = Set<String>()
            let counts = PrivacyFilterPipeline.scanForLeaks(
                in: messages, ruleset: .allBuiltins(),
                exempt: { original, category in
                    if category == .email { rescanned.insert(original) }
                    return false
                })
            #expect(counts == [.email: expected.count], "iteration \(iteration)")
            let (out, map) = try await PrivacyFilterPipeline.applyOutbound(
                messages: messages, sessionId: UUID().uuidString, providerId: UUID(), reviewMode: .autoScrub)
            let detected = await map?.snapshot().map(\.1) ?? []
            let agrees = Set(detected) == expected && rescanned == expected
            #expect(agrees, "iteration \(iteration)")
            let remaining = out.last?.content?.filter { $0 == "@" }.count
            #expect(remaining == 0)
            let leaks = PrivacyFilterPipeline.scanForLeaks(in: out, ruleset: .allBuiltins())
            #expect(leaks.isEmpty)
        }
    }
}
