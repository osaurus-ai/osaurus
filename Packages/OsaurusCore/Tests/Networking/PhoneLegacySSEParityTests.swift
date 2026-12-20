//
//  PhoneLegacySSEParityTests.swift
//  OsaurusCoreTests
//
//  A run from the iPhone app shipped against upstream main streams these
//  SSE extension events (docs/MOBILE_PROTOCOL.md), so each one must carry
//  at least the JSON keys upstream sends (extra keys are fine; the app's
//  decoders ignore them). The phone's other HTTP routes are retired.
//
//  `PhoneLegacyFixtures/upstream-sse.json` was recorded by running this file
//  on upstream main with `OSAURUS_PHONE_PARITY_RECORD=<dir>`; the recording
//  SHA is in the fixture. The events are written by the real
//  `SSEResponseWriter`.
//

import Foundation
import NIO
import NIOEmbedded
import NIOHTTP1
import Testing

@testable import OsaurusCore

@Suite("Phone run events answer as on upstream main", .serialized)
struct PhoneLegacySSEParityTests {
    struct Observed: Codable, Equatable {
        let id: String
        let status: Int
        let json: Bool
        let keys: [String]
        let error: String?
        /// Keys any element of each top-level array carries, when it has one.
        let elementKeys: [String: [String]]
    }

    struct Fixture: Codable {
        let upstreamSHA: String
        let routes: [Observed]
    }

    static let fixturesDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("PhoneLegacyFixtures")

    /// Writes `observed` when recording on upstream main; otherwise compares
    /// it with the recorded fixture.
    static func check(_ observed: [Observed], fixture name: String, ids: [String]) throws {
        if let recordDir = ProcessInfo.processInfo.environment["OSAURUS_PHONE_PARITY_RECORD"] {
            let sha = ProcessInfo.processInfo.environment["OSAURUS_PHONE_PARITY_SHA"] ?? "unknown"
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(Fixture(upstreamSHA: sha, routes: observed))
                .write(to: URL(fileURLWithPath: recordDir).appendingPathComponent(name))
            return
        }
        let fixture = try JSONDecoder().decode(
            Fixture.self, from: Data(contentsOf: fixturesDir.appendingPathComponent(name)))
        #expect(fixture.routes.map(\.id) == ids, "\(name) covers every probe")
        let differences = Self.differences(upstream: fixture.routes, ours: observed)
        #expect(differences.isEmpty, "differences from upstream main:\n\(differences.joined(separator: "\n"))")
    }

    @Test func theSSEExtensionEventsMatchUpstreamMain() throws {
        let observed = try Self.observeSSE()
        try Self.check(observed, fixture: "upstream-sse.json", ids: observed.map(\.id))
    }

    @Test func theComparisonCatchesADifference() {
        let upstream = Observed(
            id: "x", status: 200, json: true, keys: ["prompts"], error: nil, elementKeys: ["prompts": ["id", "kind"]])
        #expect(Self.differences(upstream: [upstream], ours: [upstream]).isEmpty)
        let extraKeys = Observed(
            id: "x", status: 200, json: true, keys: ["prompts", "v"], error: nil,
            elementKeys: ["prompts": ["id", "kind", "detail"]])
        #expect(Self.differences(upstream: [upstream], ours: [extraKeys]).isEmpty, "extra keys are compatible")
        let changed = [
            Observed(id: "x", status: 404, json: true, keys: ["prompts"], error: nil, elementKeys: [:]),
            Observed(id: "x", status: 200, json: true, keys: ["items"], error: nil, elementKeys: [:]),
            Observed(id: "x", status: 200, json: true, keys: ["prompts"], error: "gone", elementKeys: [:]),
            Observed(id: "x", status: 200, json: true, keys: ["prompts"], error: nil, elementKeys: ["prompts": ["id"]]),
        ]
        for ours in changed {
            #expect(Self.differences(upstream: [upstream], ours: [ours]).count == 1, "\(ours)")
        }
        #expect(Self.differences(upstream: [upstream], ours: []).count == 1, "a missing route")
    }

    /// One line per way `ours` would break a client written against
    /// `upstream`: another status or error code, a missing key, a missing
    /// key in a list's elements, or a route not answered at all.
    static func differences(upstream: [Observed], ours: [Observed]) -> [String] {
        let byId = Dictionary(uniqueKeysWithValues: ours.map { ($0.id, $0) })
        var out: [String] = []
        for expected in upstream {
            guard let actual = byId[expected.id] else {
                out.append("\(expected.id): not probed")
                continue
            }
            if actual.status != expected.status {
                out.append("\(expected.id): status \(actual.status), upstream \(expected.status)")
            }
            if actual.json != expected.json { out.append("\(expected.id): JSON body \(actual.json)") }
            if actual.error != expected.error {
                out.append("\(expected.id): error \(actual.error ?? "nil"), upstream \(expected.error ?? "nil")")
            }
            let missing = Set(expected.keys).subtracting(actual.keys)
            if !missing.isEmpty { out.append("\(expected.id): missing keys \(missing.sorted())") }
            for (key, upstreamKeys) in expected.elementKeys.sorted(by: { $0.key < $1.key }) {
                guard let elementKeys = actual.elementKeys[key] else { continue }
                let missingInElement = Set(upstreamKeys).subtracting(elementKeys)
                if !missingInElement.isEmpty {
                    out.append("\(expected.id).\(key)[0]: missing keys \(missingInElement.sorted())")
                }
            }
        }
        return out
    }

    // MARK: - Harness

    static func observeSSE() throws -> [Observed] {
        let channel = EmbeddedChannel(handler: ParityContextHandler())
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 0)).wait()
        let writer = SSEResponseWriter()
        let context = try channel.pipeline.syncOperations.context(handlerType: ParityContextHandler.self)
        writer.writeHeaders(context, extraHeaders: nil)
        _ = try channel.readOutbound(as: HTTPServerResponsePart.self)

        func next(_ id: String) throws -> Observed {
            guard case .body(.byteBuffer(var buffer))? = try channel.readOutbound(as: HTTPServerResponsePart.self),
                let text = buffer.readString(length: buffer.readableBytes),
                let payload = text.split(separator: "\n").first(where: { $0.hasPrefix("data: ") })?.dropFirst(6),
                let object = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            else { return Observed(id: id, status: 0, json: false, keys: [], error: nil, elementKeys: [:]) }
            var elementKeys: [String: [String]] = [:]
            for (key, value) in object where key.hasPrefix("osaurus_") {
                if let nested = value as? [String: Any] { elementKeys[key] = nested.keys.sorted() }
                if let first = (value as? [Any])?.first as? [String: Any] { elementKeys[key] = first.keys.sorted() }
            }
            return Observed(id: id, status: 0, json: true, keys: object.keys.sorted(), error: nil, elementKeys: elementKeys)
        }

        var out: [Observed] = []
        writer.writeAgentToolTrace(
            phase: "started", toolName: "web_fetch", callId: "call_1", model: "m", responseId: "r", created: 0,
            context: context)
        out.append(try next("agentTool.started.plain"))
        writer.writeAgentToolTrace(
            phase: "completed", toolName: "web_fetch", callId: "call_1", isError: false, endRun: false,
            detail: AgentToolTraceDetail(
                label: "Fetched", category: "web", icon: "globe", arguments: "{}", result: "ok",
                resultTruncated: false, durationMs: 12),
            model: "m", responseId: "r", created: 0, context: context)
        out.append(try next("agentTool.completed.detail"))
        writer.writePrefillProgress(
            PrefillProgressState(stage: .prefill, completedUnitCount: 1, totalUnitCount: 4, detail: "x"),
            model: "m", responseId: "r", created: 0, context: context)
        out.append(try next("prefill"))
        var omitted = RemoteRunArtifact(name: "big.bin", mime: "application/octet-stream", description: nil, size_bytes: 9)
        omitted.omitted_reason = "too_large"
        var inline = RemoteRunArtifact(name: "a.txt", mime: "text/plain", description: "d", size_bytes: 2)
        inline.bytes_base64 = "aGk="
        writer.writeArtifactsChunk([inline, omitted], model: "m", responseId: "r", created: 0, context: context)
        out.append(try next("artifacts"))
        return out
    }
}

private final class ParityContextHandler: ChannelInboundHandler {
    typealias InboundIn = Never
}
