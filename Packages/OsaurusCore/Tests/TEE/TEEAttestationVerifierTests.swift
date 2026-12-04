//
//  TEEAttestationVerifierTests.swift
//  osaurusTests
//
//  `TEEFixtures/glm-attestation.json` is a live NEAR AI report for GLM 5.3 Flash (NVIDIA evidence and
//  certificates stripped). Its quotes verify through OsaurusTEE against collateral replayed from
//  `TEEFixtures/collateral.json` at the recording time; `OSAURUS_TEE_RECORD=1` re-records it.
//

import CryptoKit
import Foundation
import OsaurusTEE
import Testing

@testable import OsaurusCore

@Suite("TEE attestation verifier")
struct TEEAttestationVerifierTests {
    static let nonce = Data(hexEncoded: "80e6752c4456ba713595f859d93b6a5c5e6b340098d32cfa305e25bf2496c813")!
    static let upstream = "z-ai/glm-5.3-flash"

    private struct Recording: Codable {
        struct Entry: Codable {
            var status: Int
            var headers: [String: String]
            var body: String
        }

        var now: Double
        var responses: [String: Entry]
    }

    private final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var responses: [String: Recording.Entry] = [:]

        func get(_ url: URL) throws -> TDXHTTPResponse {
            let response = try URLSessionCollateralFetcher.shared.get(url)
            lock.withLock {
                responses[url.absoluteString] = .init(
                    status: response.status, headers: response.headers, body: response.body.base64EncodedString()
                )
            }
            return response
        }
    }

    private static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "TEEFixtures"))
        return try Data(contentsOf: url)
    }

    private static func report() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: fixture("glm-attestation.json")) as? [String: Any])
    }

    private static func encode(_ report: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: report)
    }

    private static func replayed() throws -> (TEEAttestationVerifier, Date) {
        let rec = try JSONDecoder().decode(Recording.self, from: fixture("collateral.json"))
        let now = Date(timeIntervalSince1970: rec.now)
        let verifier = TEEAttestationVerifier { quote in
            try await TDXQuoteVerifier.verify(quote: quote, now: now) { url in
                guard let entry = rec.responses[url.absoluteString] else { throw URLError(.fileDoesNotExist) }
                return TDXHTTPResponse(
                    status: entry.status, headers: entry.headers, body: Data(base64Encoded: entry.body) ?? Data()
                )
            }
        }
        return (verifier, now)
    }

    /// Accepts any quote and reports the fields the quote carries, so binding checks can be
    /// exercised on edited reports without a matching Intel signature.
    private static func unsignedVerifier(tcbStatus: String = "UpToDate", debug: Bool = false)
        -> TEEAttestationVerifier
    {
        TEEAttestationVerifier { quote in
            let body = Data(quote.dropFirst(48))
            var attributes = body.subdata(in: 120 ..< 128)
            if debug { attributes[0] |= 0x01 }
            return VerifiedTDXQuote(
                tcbStatus: tcbStatus, advisoryIDs: [], tdAttributes: attributes,
                mrTD: body.subdata(in: 136 ..< 184), mrConfigID: body.subdata(in: 184 ..< 232),
                rtMR: [Data(count: 48), Data(count: 48), Data(count: 48), body.subdata(in: 472 ..< 520)],
                reportData: body.subdata(in: 520 ..< 584)
            )
        }
    }

    @Test func recordCollateral() async throws {
        guard ProcessInfo.processInfo.environment["OSAURUS_TEE_RECORD"] == "1" else { return }
        let recorder = Recorder()
        let now = Date()
        let verifier = TEEAttestationVerifier { quote in
            try await TDXQuoteVerifier.verify(quote: quote, now: now) { try recorder.get($0) }
        }
        let result = try await verifier.verify(
            report: Self.encode(Self.report()), nonce: Self.nonce, upstreamModel: Self.upstream, now: now
        )
        #expect(result.model.publicKey.count == 64)
        let out = Recording(now: now.timeIntervalSince1970.rounded(.down), responses: recorder.responses)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("TEEFixtures/collateral.json")
        try encoder.encode(out).write(to: path)
    }

    @Test func verifiesLiveReport() async throws {
        let (verifier, now) = try Self.replayed()
        let result = try await verifier.verify(
            report: Self.encode(Self.report()), nonce: Self.nonce, upstreamModel: Self.upstream, now: now
        )
        let first = try #require((Self.report()["model_attestations"] as? [[String: Any]])?.first)
        #expect(result.model.address == (first["signing_address"] as? String)?.lowercased())
        #expect(result.model.publicKey.hexEncodedString == first["signing_public_key"] as? String)
        #expect(result.model.tcbStatus.isEmpty == false)
        #expect(result.upstreamModel == Self.upstream)
    }

    @Test func rejectsOtherNonce() async throws {
        let (verifier, now) = try Self.replayed()
        var other = Self.nonce
        other[other.startIndex] ^= 0xFF
        await #expect(throws: TEEAttestationError.nonceMismatch) {
            try await verifier.verify(report: Self.encode(Self.report()), nonce: other, upstreamModel: Self.upstream, now: now)
        }
    }

    @Test func rejectsOtherModel() async throws {
        let (verifier, now) = try Self.replayed()
        await #expect(throws: TEEAttestationError.noModelAttestation("deepseek-ai/other")) {
            try await verifier.verify(
                report: Self.encode(Self.report()), nonce: Self.nonce, upstreamModel: "deepseek-ai/other", now: now
            )
        }
    }

    /// The report's nonce field is not what binds it: rewriting it to match a different request
    /// still fails, on report data.
    @Test func rejectsReplayedQuoteUnderNewNonce() async throws {
        let verifier = Self.unsignedVerifier()
        var other = Self.nonce
        other[other.startIndex] ^= 0xFF
        var report = try Self.report()
        report = Self.mapAttestations(report) { $0["request_nonce"] = other.hexEncodedString }
        await #expect(throws: TEEAttestationError.reportDataMismatch) {
            try await verifier.verify(report: Self.encode(report), nonce: other, upstreamModel: Self.upstream)
        }
    }

    @Test func rejectsSwappedEncryptionKey() async throws {
        let verifier = Self.unsignedVerifier()
        let stranger = P256KTestKey.publicKeyHex
        let report = Self.mapAttestations(try Self.report()) { $0["signing_public_key"] = stranger }
        await #expect(throws: TEEAttestationError.keyAddressMismatch) {
            try await verifier.verify(report: Self.encode(report), nonce: Self.nonce, upstreamModel: Self.upstream)
        }
    }

    @Test func rejectsEditedAppCompose() async throws {
        let verifier = Self.unsignedVerifier()
        let report = Self.mapAttestations(try Self.report()) { doc in
            var info = doc["info"] as! [String: Any]
            var tcb = info["tcb_info"] as! [String: Any]
            tcb["app_compose"] = (tcb["app_compose"] as! String) + " "
            info["tcb_info"] = tcb
            doc["info"] = info
        }
        await #expect(throws: TEEAttestationError.configMismatch) {
            try await verifier.verify(report: Self.encode(report), nonce: Self.nonce, upstreamModel: Self.upstream)
        }
    }

    @Test func rejectsEditedEventLog() async throws {
        let verifier = Self.unsignedVerifier()
        let report = Self.mapAttestations(try Self.report()) { doc in
            var log = doc["event_log"] as! [[String: Any]]
            let index = log.firstIndex { ($0["imr"] as? Int) == 3 }!
            log[index]["event_payload"] = "00"
            log[index]["digest"] = ""
            doc["event_log"] = log
        }
        await #expect(throws: TEEAttestationError.eventLogMismatch) {
            try await verifier.verify(report: Self.encode(report), nonce: Self.nonce, upstreamModel: Self.upstream)
        }
    }

    @Test func rejectsDebugAndRevoked() async throws {
        let report = try Self.encode(Self.report())
        await #expect(throws: TEEAttestationError.debugEnclave) {
            try await Self.unsignedVerifier(debug: true).verify(report: report, nonce: Self.nonce, upstreamModel: Self.upstream)
        }
        await #expect(throws: TEEAttestationError.revokedPlatform) {
            try await Self.unsignedVerifier(tcbStatus: "Revoked").verify(
                report: report, nonce: Self.nonce, upstreamModel: Self.upstream
            )
        }
    }

    @Test func outOfDatePlatformIsSurfacedNotRejected() async throws {
        let result = try await Self.unsignedVerifier(tcbStatus: "OutOfDate").verify(
            report: Self.encode(Self.report()), nonce: Self.nonce, upstreamModel: Self.upstream
        )
        #expect(result.model.tcbStatus == "OutOfDate")
    }

    @Test func fallsBackToNextReplica() async throws {
        var report = try Self.report()
        var models = report["model_attestations"] as! [[String: Any]]
        models[0]["signing_public_key"] = P256KTestKey.publicKeyHex
        report["model_attestations"] = models
        let result = try await Self.unsignedVerifier().verify(
            report: Self.encode(report), nonce: Self.nonce, upstreamModel: Self.upstream
        )
        #expect(result.model.address == (models[1]["signing_address"] as? String)?.lowercased())
    }

    @Test func gatewayReportIsNotNeeded() async throws {
        var report = try Self.report()
        var gateway = report["gateway_attestation"] as! [String: Any]
        gateway["request_nonce"] = String(repeating: "0", count: 64)
        report["gateway_attestation"] = gateway
        let result = try await Self.unsignedVerifier().verify(
            report: Self.encode(report), nonce: Self.nonce, upstreamModel: Self.upstream
        )
        #expect(result.model.publicKey.count == 64)
    }

    @Test func cacheReusesAndExpires() async throws {
        let cache = TEEAttestationCache(ttl: 60, capacity: 2)
        let loads = Counter()
        let t0 = Date()
        let make: @Sendable (Date) -> TEEVerifiedAttestation = { at in
            TEEVerifiedAttestation(
                upstreamModel: "m",
                model: TEEVerifiedSigner(address: "0x", publicKey: Data(count: 64), tcbStatus: "UpToDate", advisoryIDs: []),
                verifiedAt: at
            )
        }
        _ = try await cache.attestation(for: "a", now: t0) { await loads.bump(); return make(t0) }
        _ = try await cache.attestation(for: "a", now: t0.addingTimeInterval(30)) { await loads.bump(); return make(t0) }
        #expect(await loads.value == 1)
        let later = t0.addingTimeInterval(61)
        _ = try await cache.attestation(for: "a", now: later) { await loads.bump(); return make(later) }
        #expect(await loads.value == 2)
        await cache.invalidate("a")
        _ = try await cache.attestation(for: "a", now: later) { await loads.bump(); return make(later) }
        #expect(await loads.value == 3)
    }

    @Test func cacheCoalescesConcurrentLoads() async throws {
        let cache = TEEAttestationCache()
        let loads = Counter()
        let now = Date()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    _ = try await cache.attestation(for: "m", now: now) {
                        await loads.bump()
                        try await Task.sleep(nanoseconds: 50_000_000)
                        return TEEVerifiedAttestation(
                            upstreamModel: "m",
                            model: TEEVerifiedSigner(address: "0x", publicKey: Data(count: 64), tcbStatus: "", advisoryIDs: []),
                            verifiedAt: now
                        )
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await loads.value == 1)
    }

    private static func mapAttestations(_ report: [String: Any], _ edit: (inout [String: Any]) -> Void) -> [String: Any] {
        var report = report
        var models = report["model_attestations"] as! [[String: Any]]
        for i in models.indices { edit(&models[i]) }
        report["model_attestations"] = models
        return report
    }
}

private actor Counter {
    private(set) var value = 0
    func bump() { value += 1 }
}

/// A key nobody attested: secp256k1 generator point G (private key 1).
private enum P256KTestKey {
    static let publicKeyHex =
        "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        + "483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8"
}