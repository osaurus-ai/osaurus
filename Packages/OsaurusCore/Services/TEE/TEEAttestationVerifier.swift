//
//  TEEAttestationVerifier.swift
//  osaurus
//
//  Checks a NEAR AI attestation report on-device: each Intel TDX quote through OsaurusTEE
//  (dcap-qvl), then what the quote binds. Report data must carry the enclave's signing address
//  and our nonce, the model's encryption key must hash to that address, MRCONFIGID must be the
//  hash of the published app_compose, and the RTMR3 event log must replay to the quoted value.
//  See docs/confidential-inference.md in osaurus-router for the report format.
//

import CryptoKit
import Foundation
import OsaurusTEE

/// An enclave signing identity that passed attestation.
struct TEEVerifiedSigner: Sendable, Equatable {
    /// Lowercase `0x` address: keccak256 of the public key, last 20 bytes.
    let address: String
    /// Uncompressed secp256k1 key without the `04` prefix (64 bytes): what turns are sealed to.
    let publicKey: Data
    /// Intel's TCB status for the platform, e.g. `UpToDate` or `OutOfDate`.
    let tcbStatus: String
    let advisoryIDs: [String]
}

struct TEEVerifiedAttestation: Sendable, Equatable {
    let upstreamModel: String
    /// The model replica requests are encrypted to.
    let model: TEEVerifiedSigner
    let verifiedAt: Date
}

enum TEEAttestationError: Error, Equatable, CustomStringConvertible {
    case malformed(String)
    case noModelAttestation(String)
    case unsupportedSigningAlgo(String)
    case nonceMismatch
    case quoteNotVerified(String)
    case revokedPlatform
    case debugEnclave
    case reportDataMismatch
    case keyAddressMismatch
    case configMismatch
    case eventLogMismatch

    var description: String {
        switch self {
        case .malformed(let what): return "malformed attestation: \(what)"
        case .noModelAttestation(let model): return "no attestation for \(model)"
        case .unsupportedSigningAlgo(let algo): return "unsupported signing algorithm \(algo)"
        case .nonceMismatch: return "attestation is not for this request's nonce"
        case .quoteNotVerified(let reason): return "TDX quote not verified: \(reason)"
        case .revokedPlatform: return "the enclave's platform TCB is revoked"
        case .debugEnclave: return "the enclave runs in debug mode"
        case .reportDataMismatch: return "the quote does not bind this signing key and nonce"
        case .keyAddressMismatch: return "the encryption key does not match the attested address"
        case .configMismatch: return "MRCONFIGID does not match the published app_compose"
        case .eventLogMismatch: return "the RTMR3 event log does not replay to the quoted value"
        }
    }
}

struct TEEAttestationVerifier: Sendable {
    typealias QuoteCheck = @Sendable (Data) async throws -> VerifiedTDXQuote

    private let verifyQuote: QuoteCheck

    init(verifyQuote: @escaping QuoteCheck = TEEAttestationVerifier.liveQuoteCheck) {
        self.verifyQuote = verifyQuote
    }

    static let liveQuoteCheck: QuoteCheck = { quote in
        try await TDXQuoteVerifier.verify(quote: quote, get: { try TEECollateralCache.shared.get($0) })
    }

    /// Verifies the report for `upstreamModel` against the 32-byte `nonce` sent with the request.
    /// Model replicas are tried in order and the first that verifies is used.
    func verify(report: Data, nonce: Data, upstreamModel: String, now: Date = Date()) async throws
        -> TEEVerifiedAttestation
    {
        guard nonce.count == 32 else { throw TEEAttestationError.malformed("nonce") }
        guard let root = try? JSONSerialization.jsonObject(with: report) as? [String: Any] else {
            throw TEEAttestationError.malformed("report JSON")
        }
        let candidates = (root["model_attestations"] as? [[String: Any]] ?? []).filter {
            ($0["model_name"] as? String).map { $0 == upstreamModel } ?? true
        }
        guard !candidates.isEmpty else { throw TEEAttestationError.noModelAttestation(upstreamModel) }

        var firstError: Error?
        var model: TEEVerifiedSigner?
        for candidate in candidates {
            do {
                model = try await verifyEnclave(candidate, nonce: nonce)
                break
            } catch {
                firstError = firstError ?? error
            }
        }
        guard let model else { throw firstError ?? TEEAttestationError.noModelAttestation(upstreamModel) }
        return TEEVerifiedAttestation(upstreamModel: upstreamModel, model: model, verifiedAt: now)
    }

    private func verifyEnclave(_ doc: [String: Any], nonce: Data) async throws
        -> TEEVerifiedSigner
    {
        let algo = doc["signing_algo"] as? String ?? ""
        guard algo == "ecdsa" else { throw TEEAttestationError.unsupportedSigningAlgo(algo) }
        guard let nonceHex = doc["request_nonce"] as? String,
            Data(hexEncoded: nonceHex.lowercased()) == nonce
        else { throw TEEAttestationError.nonceMismatch }
        guard let addressHex = doc["signing_address"] as? String,
            let address = Data(hexEncoded: Self.strip0x(addressHex).lowercased()), address.count == 20
        else { throw TEEAttestationError.malformed("signing_address") }

        guard let keyHex = doc["signing_public_key"] as? String,
            var key = Data(hexEncoded: Self.strip0x(keyHex).lowercased())
        else { throw TEEAttestationError.malformed("signing_public_key") }
        if key.count == 65, key.first == 0x04 { key = key.dropFirst() }
        guard key.count == 64 else { throw TEEAttestationError.malformed("signing_public_key") }
        guard Keccak256.hash(data: key).suffix(20) == address else { throw TEEAttestationError.keyAddressMismatch }
        let publicKey = Data(key)

        guard let quoteHex = doc["intel_quote"] as? String, let quote = Data(hexEncoded: quoteHex) else {
            throw TEEAttestationError.malformed("intel_quote")
        }
        let verified: VerifiedTDXQuote
        do {
            verified = try await verifyQuote(quote)
        } catch {
            throw TEEAttestationError.quoteNotVerified(String(describing: error))
        }
        guard verified.tcbStatus != "Revoked" else { throw TEEAttestationError.revokedPlatform }
        guard let attributes = verified.tdAttributes.first, attributes & 0x01 == 0 else {
            throw TEEAttestationError.debugEnclave
        }
        var expectedReportData = address
        expectedReportData.append(Data(count: 12))
        expectedReportData.append(nonce)
        guard verified.reportData == expectedReportData else {
            throw TEEAttestationError.reportDataMismatch
        }

        let tcbInfo = try Self.object(doc["info"].flatMap { ($0 as? [String: Any])?["tcb_info"] }, "tcb_info")
        guard let compose = tcbInfo["app_compose"] as? String else {
            throw TEEAttestationError.malformed("app_compose")
        }
        var expectedConfig = Data([0x01])
        expectedConfig.append(contentsOf: SHA256.hash(data: Data(compose.utf8)))
        expectedConfig.append(Data(count: 15))
        guard verified.mrConfigID == expectedConfig else { throw TEEAttestationError.configMismatch }

        let events = try Self.array(doc["event_log"] ?? tcbInfo["event_log"], "event_log")
        guard verified.rtMR.count == 4, try Self.replayRTMR3(events) == verified.rtMR[3] else {
            throw TEEAttestationError.eventLogMismatch
        }

        return TEEVerifiedSigner(
            address: "0x" + address.hexEncodedString,
            publicKey: publicKey,
            tcbStatus: verified.tcbStatus,
            advisoryIDs: verified.advisoryIDs
        )
    }

    /// dstack extends RTMR3 with `sha384(event_type_le32 || ":" || event || ":" || payload)` for each
    /// runtime event; a listed digest must equal that recomputation.
    static func replayRTMR3(_ events: [[String: Any]]) throws -> Data {
        var register = Data(count: 48)
        for event in events where (event["imr"] as? Int) == 3 {
            guard let type = (event["event_type"] as? NSNumber)?.uint32Value else {
                throw TEEAttestationError.malformed("event_type")
            }
            let name = event["event"] as? String ?? ""
            guard let payload = Data(hexEncoded: event["event_payload"] as? String ?? "") else {
                throw TEEAttestationError.malformed("event_payload")
            }
            var preimage = withUnsafeBytes(of: type.littleEndian) { Data($0) }
            preimage.append(0x3A)
            preimage.append(contentsOf: Array(name.utf8))
            preimage.append(0x3A)
            preimage.append(payload)
            let digest = Data(SHA384.hash(data: preimage))
            if let listed = event["digest"] as? String, !listed.isEmpty, Data(hexEncoded: listed.lowercased()) != digest {
                throw TEEAttestationError.eventLogMismatch
            }
            register = Data(SHA384.hash(data: register + digest))
        }
        return register
    }

    /// NEAR serves some nested documents as JSON strings and others inline.
    private static func object(_ value: Any?, _ what: String) throws -> [String: Any] {
        if let dict = value as? [String: Any] { return dict }
        if let text = value as? String, let dict = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            return dict
        }
        throw TEEAttestationError.malformed(what)
    }

    private static func array(_ value: Any?, _ what: String) throws -> [[String: Any]] {
        if let list = value as? [[String: Any]] { return list }
        if let text = value as? String, let list = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] {
            return list
        }
        throw TEEAttestationError.malformed(what)
    }

    private static func strip0x(_ hex: String) -> String {
        hex.hasPrefix("0x") || hex.hasPrefix("0X") ? String(hex.dropFirst(2)) : hex
    }
}

/// In-memory collateral cache shared by every quote check. Collateral changes at most daily and
/// is checked against the verification time anyway, so an hour of reuse only saves round trips.
final class TEECollateralCache: @unchecked Sendable {
    static let shared = TEECollateralCache()

    private let lock = NSLock()
    private var entries: [URL: (response: TDXHTTPResponse, expires: Date)] = [:]
    private let ttl: TimeInterval
    private let upstream: TDXHTTPGet

    init(ttl: TimeInterval = 3600, upstream: @escaping TDXHTTPGet = { try URLSessionCollateralFetcher.shared.get($0) }) {
        self.ttl = ttl
        self.upstream = upstream
    }

    func get(_ url: URL) throws -> TDXHTTPResponse {
        let now = Date()
        if let hit = lock.withLock({ entries[url] }), hit.expires > now { return hit.response }
        let response = try upstream(url)
        if (200 ..< 300).contains(response.status) {
            lock.withLock { entries[url] = (response, now.addingTimeInterval(ttl)) }
        }
        return response
    }
}

/// Verified attestations per router model, reused for a bounded time and shared between
/// concurrent sends so one verification serves them all.
actor TEEAttestationCache {
    static let shared = TEEAttestationCache()

    private let ttl: TimeInterval
    private let capacity: Int
    private var entries: [String: TEEVerifiedAttestation] = [:]
    private var inFlight: [String: Task<TEEVerifiedAttestation, Error>] = [:]

    init(ttl: TimeInterval = 600, capacity: Int = 16) {
        self.ttl = ttl
        self.capacity = capacity
    }

    func attestation(
        for model: String,
        now: Date = Date(),
        load: @escaping @Sendable () async throws -> TEEVerifiedAttestation
    ) async throws -> TEEVerifiedAttestation {
        if let hit = entries[model], now.timeIntervalSince(hit.verifiedAt) < ttl { return hit }
        if let task = inFlight[model] { return try await task.value }
        let task = Task { try await load() }
        inFlight[model] = task
        defer { inFlight[model] = nil }
        let result = try await task.value
        store(result, for: model)
        return result
    }

    func invalidate(_ model: String) {
        entries[model] = nil
    }

    private func store(_ result: TEEVerifiedAttestation, for model: String) {
        entries[model] = result
        guard entries.count > capacity else { return }
        let oldest = entries.min { $0.value.verifiedAt < $1.value.verifiedAt }?.key
        if let oldest { entries[oldest] = nil }
    }
}
