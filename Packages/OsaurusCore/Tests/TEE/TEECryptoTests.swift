//
//  TEECryptoTests.swift
//  osaurusTests
//
//  `TEEFixtures/e2ee-v4.json` is NEAR's v4 vector file (nearai/inference-proxy
//  tests/fixtures/e2ee-v4.json at 71ab6d1); only the ECDSA suite applies here.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("TEE cipher and receipts")
struct TEECryptoTests {
    private struct Frame: Decodable {
        let frame_kind: UInt8
        let chunk_seq: UInt64
        let is_final: Bool
        let aad_hex: String
        let plaintext: AnyJSON
        let ciphertext_hex: String
        let response_key_hex: String?
    }

    private struct Request: Decodable {
        let stream: Bool
        let inner_json: AnyJSON
        let aad_hex: String
        let shared_secret_hex: String
        let ciphertext_hex: String
    }

    private struct SSE: Decodable {
        let response_key_hex: String
        let events: [Frame]
        let end: Frame
        let abort: Frame
    }

    private struct Suite: Decodable {
        let suite_id: UInt8
        let model_private_key_hex: String
        let model_public_key_hex: String
        let client_private_key_hex: String
        let client_public_key_header_hex: String
        let canonical_reply_public_key_hex: String
        let endpoint_path: String
        let model: String
        let unix_secs: UInt64
        let request_nonce_hex: String
        let response_salt_hex: String
        let request: Request
        let json_response: Frame
        let stream_request: Request
        let sse: SSE
    }

    private struct PadmeCase: Decodable {
        let input: Int
        let padme: Int
        let req_padded: Int
        let resp_padded: Int
    }

    private struct File: Decodable {
        let padme_cases: [PadmeCase]
        let suites: [String: Suite]
    }

    /// Any JSON value, compared structurally.
    private struct AnyJSON: Decodable, Equatable {
        let value: NSObject

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(RawJSON.self)
            value = raw.object
        }

        init(data: Data) throws {
            value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as! NSObject
        }

        static func == (a: AnyJSON, b: AnyJSON) -> Bool { a.value.isEqual(b.value) }
    }

    private struct RawJSON: Decodable {
        let object: NSObject

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { object = NSNull(); return }
            if let b = try? c.decode(Bool.self) { object = NSNumber(value: b); return }
            if let i = try? c.decode(Int64.self) { object = NSNumber(value: i); return }
            if let d = try? c.decode(Double.self) { object = NSNumber(value: d); return }
            if let s = try? c.decode(String.self) { object = s as NSString; return }
            if let a = try? c.decode([RawJSON].self) { object = a.map(\.object) as NSArray; return }
            let o = try c.decode([String: RawJSON].self)
            object = o.mapValues(\.object) as NSDictionary
        }
    }

    private static func file() throws -> File {
        let url = try #require(Bundle.module.url(forResource: "e2ee-v4.json", withExtension: nil, subdirectory: "TEEFixtures"))
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }

    private static func ecdsa() throws -> Suite {
        try #require(try file().suites["ecdsa"])
    }

    private static func hex(_ s: String) -> Data { Data(hexEncoded: s)! }

    // MARK: v4 vectors

    @Test func padmeMatchesNEAR() throws {
        for c in try Self.file().padme_cases {
            #expect(TEECipher.padmeLength(c.input) == c.padme, "padme(\(c.input))")
            #expect(TEECipher.paddedLength(c.input, minBlock: TEECipher.requestMinBlock) == c.req_padded)
            #expect(TEECipher.paddedLength(c.input, minBlock: TEECipher.responseMinBlock) == c.resp_padded)
        }
    }

    @Test func keysAndRequestAADMatchNEAR() throws {
        let v = try Self.ecdsa()
        #expect(v.suite_id == 1)
        let reply = try TEEReplyKey(secret: Self.hex(v.client_private_key_hex))
        #expect(reply.publicKey.hexEncodedString == v.canonical_reply_public_key_hex)
        #expect(reply.publicKey.dropFirst().hexEncodedString == v.client_public_key_header_hex)
        #expect(try TEECipher.publicKey(of: Self.hex(v.model_private_key_hex)).dropFirst().hexEncodedString == v.model_public_key_hex)
        for request in [v.request, v.stream_request] {
            let aad = TEECipher.requestAAD(reply: reply.publicKey, endpoint: v.endpoint_path, model: v.model, stream: request.stream)
            #expect(aad.hexEncodedString == request.aad_hex)
            // The header form (no prefix) canonicalizes to the same AAD.
            #expect(
                TEECipher.requestAAD(
                    reply: Self.hex(v.client_public_key_header_hex), endpoint: v.endpoint_path, model: v.model,
                    stream: request.stream
                ) == aad
            )
        }
    }

    @Test func opensNEARRequests() throws {
        let v = try Self.ecdsa()
        for request in [v.request, v.stream_request] {
            let opened = try TEECipher.openRequest(
                Self.hex(request.ciphertext_hex), modelSecret: Self.hex(v.model_private_key_hex), aad: Self.hex(request.aad_hex)
            )
            #expect(opened.sharedSecret.hexEncodedString == request.shared_secret_hex)
            #expect(opened.unixSeconds == v.unix_secs)
            #expect(opened.requestNonce.hexEncodedString == v.request_nonce_hex)
            #expect(try AnyJSON(data: opened.innerJSON) == request.inner_json)
        }
    }

    @Test func opensNEARResponses() throws {
        let v = try Self.ecdsa()
        let reply = Self.hex(v.canonical_reply_public_key_hex)
        func opener(_ request: Request) -> TEEResponseOpener {
            TEEResponseOpener(
                sealed: TEESealedRequest(
                    ciphertext: Data(), sharedSecret: Self.hex(request.shared_secret_hex), requestNonce: Self.hex(v.request_nonce_hex)
                ),
                reply: reply, endpoint: v.endpoint_path, stream: request.stream
            )
        }
        func check(_ frame: Frame, _ opener: inout TEEResponseOpener) throws {
            let kind = try #require(TEECipher.FrameKind(rawValue: frame.frame_kind))
            let aad = TEECipher.responseAAD(
                reply: reply, requestNonce: Self.hex(v.request_nonce_hex), salt: Self.hex(v.response_salt_hex),
                endpoint: v.endpoint_path, stream: opener.stream, kind: kind, seq: frame.chunk_seq, isFinal: frame.is_final
            )
            #expect(aad.hexEncodedString == frame.aad_hex)
            let json = try opener.open(frame.ciphertext_hex, kind: kind, seq: frame.chunk_seq, isFinal: frame.is_final)
            #expect(try AnyJSON(data: json) == frame.plaintext)
        }

        let jsonKey = TEECipher.responseKey(
            sharedSecret: Self.hex(v.request.shared_secret_hex), salt: Self.hex(v.response_salt_hex), reply: reply,
            requestNonce: Self.hex(v.request_nonce_hex)
        )
        #expect(jsonKey.withUnsafeBytes { Data($0) }.hexEncodedString == v.json_response.response_key_hex)
        var single = opener(v.request)
        try check(v.json_response, &single)

        let sseKey = TEECipher.responseKey(
            sharedSecret: Self.hex(v.stream_request.shared_secret_hex), salt: Self.hex(v.response_salt_hex), reply: reply,
            requestNonce: Self.hex(v.request_nonce_hex)
        )
        #expect(sseKey.withUnsafeBytes { Data($0) }.hexEncodedString == v.sse.response_key_hex)
        var stream = opener(v.stream_request)
        for event in v.sse.events { try check(event, &stream) }
        try check(v.sse.end, &stream)
        var aborted = opener(v.stream_request)
        try check(v.sse.events[0], &aborted)
        try check(v.sse.abort, &aborted)
    }

    @Test func responseBindsKindSequenceAndSalt() throws {
        let v = try Self.ecdsa()
        var opener = TEEResponseOpener(
            sealed: TEESealedRequest(
                ciphertext: Data(), sharedSecret: Self.hex(v.stream_request.shared_secret_hex),
                requestNonce: Self.hex(v.request_nonce_hex)
            ),
            reply: Self.hex(v.canonical_reply_public_key_hex), endpoint: v.endpoint_path, stream: true
        )
        let first = v.sse.events[0].ciphertext_hex
        #expect(throws: TEECipherError.authenticationFailed) { try opener.open(first, kind: .streamEvent, seq: 1, isFinal: false) }
        #expect(throws: TEECipherError.authenticationFailed) { try opener.open(first, kind: .streamEnd, seq: 0, isFinal: true) }
        _ = try opener.open(first, kind: .streamEvent, seq: 0, isFinal: false)
        // A frame under a different salt is rejected once the salt is pinned.
        var resalted = Self.hex(v.sse.events[1].ciphertext_hex)
        resalted[0] ^= 0x01
        #expect(throws: TEECipherError.authenticationFailed) {
            try opener.open(resalted.hexEncodedString, kind: .streamEvent, seq: 1, isFinal: false)
        }
        #expect(throws: TEECipherError.malformedCiphertext) { try opener.open("abcd", kind: .streamEvent, seq: 1, isFinal: false) }
    }

    @Test func requestRoundTripAndBinding() throws {
        let model = try TEEReplyKey.generate()
        let reply = try TEEReplyKey.generate()
        let inner = Data(#"{"model":"m","messages":[{"role":"user","content":"héllo"}],"stream":true}"#.utf8)
        let now = Date(timeIntervalSince1970: 1_796_050_000)
        let sealed = try TEECipher.sealRequest(
            innerJSON: inner, modelPublicKey: model.publicKey.dropFirst(), reply: reply, model: "m", stream: true, now: now
        )
        #expect(sealed.ciphertext.count == TEECipher.requestOverhead + TEECipher.requestMinBlock)
        let aad = TEECipher.requestAAD(reply: reply.publicKey, endpoint: TEECipher.chatEndpoint, model: "m", stream: true)
        let opened = try TEECipher.openRequest(sealed.ciphertext, modelSecret: model.secret, aad: aad)
        #expect(opened.innerJSON == inner)
        #expect(opened.unixSeconds == 1_796_050_000)
        #expect(opened.requestNonce == sealed.requestNonce)
        #expect(opened.sharedSecret == sealed.sharedSecret)

        let otherModel = TEECipher.requestAAD(reply: reply.publicKey, endpoint: TEECipher.chatEndpoint, model: "n", stream: true)
        #expect(throws: TEECipherError.authenticationFailed) {
            try TEECipher.openRequest(sealed.ciphertext, modelSecret: model.secret, aad: otherModel)
        }
        let again = try TEECipher.sealRequest(innerJSON: inner, modelPublicKey: model.publicKey, reply: reply, model: "m", stream: true)
        #expect(again.ciphertext != sealed.ciphertext)
        #expect(again.requestNonce != sealed.requestNonce)
    }

    @Test func rejectsInvalidKeysAndFrames() throws {
        #expect(throws: TEECipherError.invalidKey) { try TEEReplyKey(secret: Data(count: 32)) }
        #expect(throws: TEECipherError.invalidKey) {
            try TEECipher.sealRequest(
                innerJSON: Data("{}".utf8), modelPublicKey: Data(repeating: 7, count: 64), reply: TEEReplyKey.generate(),
                model: "m", stream: true
            )
        }
        #expect(throws: TEECipherError.malformedFrame) { try TEECipher.unpadResponse(Data([0, 0, 0, 0])) }
        // Non-canonical length: a 2-byte payload must pad to 64 bytes.
        #expect(throws: TEECipherError.malformedFrame) { try TEECipher.unpadResponse(Data([0, 0, 0, 2, 0x7B, 0x7D])) }
        var nonZero = Data([0, 0, 0, 2, 0x7B, 0x7D]) + Data(count: 58)
        #expect(try TEECipher.unpadResponse(nonZero) == Data("{}".utf8))
        nonZero[63] = 1
        #expect(throws: TEECipherError.malformedFrame) { try TEECipher.unpadResponse(nonZero) }
        #expect(TEECipher.hex(Data([0x00, 0xAB, 0x7F])) == "00ab7f")
    }

    // MARK: Receipts

    private struct Signer {
        let secret: Data
        let address: String

        init() throws {
            let key = try TEEReplyKey.generate()
            secret = key.secret
            address = "0x" + Keccak256.hash(data: key.publicKey.dropFirst()).suffix(20).hexEncodedString
        }

        func record(_ text: String, kind: String?) throws -> Data {
            var json: [String: Any] = [
                "text": text, "signature": "0x" + (try signEIP191Message(text, privateKey: secret)).hexEncodedString,
                "signing_address": address, "signing_algo": "ecdsa",
            ]
            if let kind { json["signature_kind"] = kind }
            return try JSONSerialization.data(withJSONObject: json)
        }
    }

    private static func attestation(model: Signer) -> TEEVerifiedAttestation {
        TEEVerifiedAttestation(
            upstreamModel: "z-ai/glm-5.3-flash",
            model: TEEVerifiedSigner(address: model.address, publicKey: Data(count: 64), tcbStatus: "UpToDate", advisoryIDs: []),
            verifiedAt: Date()
        )
    }

    private let request = Data(#"{"encrypted_request":"00","model":"z-ai/glm-5.3-flash","stream":true}"#.utf8)
    private let response = Data("data: {}\n\ndata: [DONE]\n\n".utf8)

    private var hashes: String {
        "\(TEEReceiptVerifier.sha256Hex(request)):\(TEEReceiptVerifier.sha256Hex(response))"
    }

    @Test func modelEnclaveReceipt() throws {
        let model = try Signer()
        let text = "z-ai/glm-5.3-flash:\(hashes)"
        for kind in ["provider_tee", nil] {
            try TEEReceiptVerifier.verify(
                record: model.record(text, kind: kind), requestBody: request, responseBytes: response,
                attestation: Self.attestation(model: model)
            )
        }
    }

    @Test func rejectsGatewayReceipts() throws {
        let model = try Signer()
        #expect(throws: TEEReceiptError.notModelSigned) {
            try TEEReceiptVerifier.verify(
                record: model.record(hashes, kind: "gateway"), requestBody: request, responseBytes: response,
                attestation: Self.attestation(model: model)
            )
        }
        // Without a kind, a gateway-shaped text does not name the model.
        #expect(throws: TEEReceiptError.unexpectedText) {
            try TEEReceiptVerifier.verify(
                record: model.record(hashes, kind: nil), requestBody: request, responseBytes: response,
                attestation: Self.attestation(model: model)
            )
        }
    }

    @Test func rejectsWrongBytesAndSigners() throws {
        let model = try Signer()
        let stranger = try Signer()
        let att = Self.attestation(model: model)
        let text = "z-ai/glm-5.3-flash:\(hashes)"
        #expect(throws: TEEReceiptError.unexpectedText) {
            try TEEReceiptVerifier.verify(
                record: model.record(text, kind: "provider_tee"), requestBody: request,
                responseBytes: response + Data("x".utf8), attestation: att
            )
        }
        #expect(throws: TEEReceiptError.signerMismatch) {
            try TEEReceiptVerifier.verify(
                record: stranger.record(text, kind: "provider_tee"), requestBody: request, responseBytes: response, attestation: att
            )
        }
        #expect(throws: TEEReceiptError.malformed) {
            try TEEReceiptVerifier.verify(record: Data("{}".utf8), requestBody: request, responseBytes: response, attestation: att)
        }
    }
}
