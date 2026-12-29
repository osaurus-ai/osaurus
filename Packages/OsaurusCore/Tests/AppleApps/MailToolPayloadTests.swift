//
//  MailToolPayloadTests.swift
//  OsaurusCoreTests — AppleApps
//
//  The listing tools' `matched` / `scanned` / `truncated` fields, their
//  declared output schemas, and the Mail busy gate and timeout envelope.
//  No Mail access is touched.
//

import Foundation
import Testing

@testable import OsaurusCore

private final class ListingMailService: MailServicing, @unchecked Sendable {
    var listing = MailListing()
    var error: AppleToolError?
    var composeResult: (sent: Bool, subject: String) = (false, "")
    var replyResult: (sent: Bool, subject: String) = (false, "")

    func accountCount() async throws -> Int? { 1 }
    func mailboxes() async throws -> [MailboxInfo] { [] }
    func list(_ query: MailQuery) async throws -> MailListing {
        if let error { throw error }
        return listing
    }
    func search(_ query: MailSearchQuery) async throws -> MailListing {
        if let error { throw error }
        return listing
    }
    func read(id: String, mailboxPath: String?) async throws -> MailMessageContent {
        throw error ?? AppleToolError.notFound("No message `\(id)`.")
    }
    func compose(_ draft: MailDraft) async throws -> (sent: Bool, subject: String) {
        if let error { throw error }
        return composeResult
    }
    func reply(id: String, mailboxPath: String?, body: String, replyAll: Bool, send: Bool) async throws -> (
        sent: Bool, subject: String
    ) {
        if let error { throw error }
        return replyResult
    }
    func move(id: String, mailboxPath: String?, to destinationPath: String) async throws -> MailMessageSummary {
        throw AppleToolError.notFound("No message `\(id)`.")
    }
    func setStatus(id: String, mailboxPath: String?, patch: MailStatusPatch) async throws -> MailMessageSummary {
        throw AppleToolError.notFound("No message `\(id)`.")
    }
    func thread(id: String, mailboxPath: String?, limit: Int) async throws -> MailListing {
        if let error { throw error }
        return listing
    }
}

private func row(_ id: String) -> MailMessageSummary {
    MailMessageSummary(
        id: id, subject: "Subject \(id)", sender: "Ann <ann@example.com>", dateReceived: "2026-03-01T10:00:00+00:00",
        dateSent: nil, isRead: false, isFlagged: false, mailboxPath: "iCloud/INBOX")
}

private func envelope(_ raw: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
}

@Suite("Mail tools: listing payloads")
struct MailToolPayloadTests {
    private func run(_ listing: MailListing, limit: Int = 2) async throws -> [[String: Any]] {
        var results: [[String: Any]] = []
        for (tool, args) in [
            (MailListTool(service: Self.service(listing)), #"{"limit":\#(limit)}"#),
            (MailSearchTool(service: Self.service(listing)), #"{"query":"subject","limit":\#(limit)}"#),
            (MailThreadTool(service: Self.service(listing)), #"{"id":"<a@x>","limit":\#(limit)}"#),
        ] as [(OsaurusTool, String)] {
            let raw = try await tool.execute(argumentsJSON: args)
            let env = try envelope(raw)
            #expect(env["ok"] as? Bool == true, "\(tool.name): \(raw)")
            let schema = try #require(tool.outputSchema, "\(tool.name) declares an output schema")
            let output = ToolNodeExecutor.output(of: raw, declaredSchema: schema)
            let issues = JSONSchemaValidator.validate(output, against: schema)
            #expect(issues.isEmpty, "\(tool.name) output vs schema: \(issues.map(\.description))")
            results.append(try #require(env["result"] as? [String: Any]))
        }
        return results
    }

    private static func service(_ listing: MailListing) -> ListingMailService {
        let service = ListingMailService()
        service.listing = listing
        return service
    }

    @Test("matched and scanned are reported and truncated is exact")
    func exactCounts() async throws {
        for result in try await run(MailListing([row("a"), row("b")], scanned: 32_000, matched: 7)) {
            #expect(result["count"] as? Int == 2)
            #expect(result["matched"] as? Int == 7)
            #expect(result["scanned"] as? Int == 32_000)
            #expect(result["truncated"] as? Bool == true)
        }
        // A full page that held every match is not truncated.
        for result in try await run(MailListing([row("a"), row("b")], scanned: 50, matched: 2)) {
            #expect(result["truncated"] as? Bool == false)
        }
    }

    @Test("without counts the fields are omitted and truncated means the page filled")
    func unknownCounts() async throws {
        for result in try await run(MailListing([row("a"), row("b")])) {
            #expect(result["matched"] == nil && result["scanned"] == nil)
            #expect(result["truncated"] as? Bool == true)
        }
        for result in try await run(MailListing([row("a")])) {
            #expect(result["truncated"] as? Bool == false)
        }
    }

    @Test("a non-retryable Mail timeout says so in the envelope")
    func timeoutRetryable() async throws {
        let service = ListingMailService()
        let tool = MailListTool(service: service)

        service.error = .timeout("Mail did not reply.", retryable: false)
        var env = try envelope(await tool.execute(argumentsJSON: "{}"))
        #expect(env["kind"] as? String == "timeout")
        #expect(env["retryable"] as? Bool == false)
        #expect(env["outcome"] == nil)

        service.error = .timeout("Mail did not reply.")
        env = try envelope(await tool.execute(argumentsJSON: "{}"))
        #expect(env["retryable"] as? Bool == true)

        service.error = .unavailable(MailBusyGate.busyMessage, retryable: false)
        env = try envelope(await tool.execute(argumentsJSON: "{}"))
        #expect(env["kind"] as? String == "unavailable")
        #expect(env["retryable"] as? Bool == false)
    }

    @Test("mail_reply and mail_compose report sent=true only when Mail confirms send")
    func honestSendReporting() async throws {
        let service = ListingMailService()
        let replyTool = MailReplyTool(service: service)
        let composeTool = MailComposeTool(service: service)

        // Confirmed send returns sent=true.
        service.replyResult = (true, "Re: Hello")
        var env = try envelope(await replyTool.execute(argumentsJSON: #"{"id":"<a@x>","body":"Hi","send":true}"#))
        #expect(env["ok"] as? Bool == true)
        var result = try #require(env["result"] as? [String: Any])
        #expect(result["sent"] as? Bool == true)
        #expect(result["draft_open_in_mail"] as? Bool == false)

        // Unconfirmed send (service returns sent=false despite send=true) fails honestly.
        service.replyResult = (false, "Re: Hello")
        env = try envelope(await replyTool.execute(argumentsJSON: #"{"id":"<a@x>","body":"Hi","send":true}"#))
        #expect(env["ok"] as? Bool == false)
        #expect(env["kind"] as? String == "execution_error")

        // Draft mode returns sent=false, draft_open_in_mail=true.
        env = try envelope(await replyTool.execute(argumentsJSON: #"{"id":"<a@x>","body":"Hi","send":false}"#))
        #expect(env["ok"] as? Bool == true)
        result = try #require(env["result"] as? [String: Any])
        #expect(result["sent"] as? Bool == false)
        #expect(result["draft_open_in_mail"] as? Bool == true)

        // Compose refuses to send a blank body.
        service.composeResult = (true, "Hello")
        env = try envelope(
            await composeTool.execute(
                argumentsJSON: #"{"to":["a@b.com"],"subject":"Hello","body":"   ","send":true}"#))
        #expect(env["ok"] as? Bool == false)
        #expect(env["kind"] as? String == "invalid_args")

        // Compose unconfirmed send fails honestly.
        service.composeResult = (false, "Hello")
        env = try envelope(
            await composeTool.execute(
                argumentsJSON: #"{"to":["a@b.com"],"subject":"Hello","body":"Hi","send":true}"#))
        #expect(env["ok"] as? Bool == false)
        #expect(env["kind"] as? String == "execution_error")

        // Compose confirmed send succeeds.
        service.composeResult = (true, "Hello")
        env = try envelope(
            await composeTool.execute(
                argumentsJSON: #"{"to":["a@b.com"],"subject":"Hello","body":"Hi","send":true}"#))
        #expect(env["ok"] as? Bool == true)
        result = try #require(env["result"] as? [String: Any])
        #expect(result["sent"] as? Bool == true)
        #expect(result["draft_open_in_mail"] as? Bool == false)
    }
}

@Suite("Mail busy gate and id cache")
struct MailBusyGateTests {
    private final class Probe: @unchecked Sendable {
        var calls = 0
        var error: Error?
        func run() async throws {
            calls += 1
            if let error { throw error }
        }
    }

    @Test("no probe until a timeout; an answer clears the flag")
    func probeAfterTimeout() async throws {
        let gate = MailBusyGate()
        let probe = Probe()
        try await gate.check(probe: probe.run)
        #expect(probe.calls == 0)

        gate.noteTimeout()
        try await gate.check(probe: probe.run)
        #expect(probe.calls == 1)
        #expect(!gate.isBusy)
        try await gate.check(probe: probe.run)
        #expect(probe.calls == 1)
    }

    @Test("a probe timeout fails fast and keeps Mail marked busy")
    func probeTimeout() async throws {
        let gate = MailBusyGate()
        let probe = Probe()
        probe.error = AppleToolError.timeout("Mail did not reply within 4s.")
        gate.noteTimeout()
        await #expect(throws: AppleToolError.unavailable(MailBusyGate.busyMessage, retryable: false)) {
            try await gate.check(probe: probe.run)
        }
        #expect(gate.isBusy)

        probe.error = nil
        try await gate.check(probe: probe.run)
        #expect(!gate.isBusy)
        #expect(probe.calls == 2)
    }

    @Test("a probe failing for another reason leaves the error to the real call")
    func probeOtherError() async throws {
        let gate = MailBusyGate()
        let probe = Probe()
        probe.error = AppleToolError.permissionDenied(.automationMail)
        gate.noteTimeout()
        try await gate.check(probe: probe.run)
        #expect(!gate.isBusy)
    }

    @Test("the id cache evicts the oldest entry and forgets on request")
    func idCache() {
        let cache = MailIdCache(capacity: 2)
        cache.remember("<a>", path: "INBOX", internalId: 1)
        cache.remember("<b>", path: "INBOX", internalId: 2)
        cache.remember("<a>", path: "Work/INBOX", internalId: 3)
        #expect(cache.lookup("<a>")?.internalId == 3)
        cache.remember("<c>", path: "INBOX", internalId: 4)
        #expect(cache.lookup("<a>") == nil)
        #expect(cache.lookup("<b>")?.internalId == 2)
        cache.forget("<b>")
        #expect(cache.lookup("<b>") == nil)
        #expect(cache.lookup("<c>")?.path == "INBOX")
    }
}
