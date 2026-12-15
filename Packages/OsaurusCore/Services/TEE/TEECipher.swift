//
//  TEECipher.swift
//  osaurus
//
//  NEAR AI end-to-end encryption, protocol v4, ECDSA suite (nearai/inference-proxy docs/e2ee.md).
//  The whole request JSON travels as one Padme-padded frame sealed to the attested model key:
//  secp256k1 ECDH (x-coordinate) with a fresh ephemeral key, HKDF-SHA256 (empty salt, info
//  "ecdsa_encryption"), AES-256-GCM. Responses are sealed with a key derived from that same shared
//  secret and a per-run salt, and every frame's AAD binds the request nonce, frame kind and
//  sequence index, so the router can neither read, forge, reorder nor truncate them.
//

import CryptoKit
import Foundation
import P256K
import Security
import libsecp256k1

enum TEECipherError: Error, Equatable {
    case invalidKey
    case malformedCiphertext
    case authenticationFailed
    case malformedFrame
    case randomUnavailable
}

/// Fresh per request; its public key is the `client_pub_key` bound into every AAD.
struct TEEReplyKey: Sendable {
    let secret: Data
    /// Uncompressed, 65 bytes with the `04` prefix (the canonical reply key).
    let publicKey: Data

    init(secret: Data) throws {
        self.secret = secret
        publicKey = try TEECipher.publicKey(of: secret)
    }

    static func generate() throws -> TEEReplyKey {
        try TEEReplyKey(secret: TEECipher.randomSecret())
    }
}

/// One sealed request and what its responses are keyed to.
struct TEESealedRequest: Sendable {
    /// The `encrypted_request` bytes: ephemeral key (65) || nonce (12) || ciphertext and tag.
    let ciphertext: Data
    let sharedSecret: Data
    let requestNonce: Data
}

enum TEECipher {
    static let chatEndpoint = "/v1/chat/completions"
    static let requestMinBlock = 256
    static let responseMinBlock = 64
    static let requestOverhead = 65 + 12 + 16
    static let responseOverhead = 16 + 12 + 16

    enum FrameKind: UInt8, Sendable {
        case response = 0x01
        case streamEvent = 0x02
        case streamEnd = 0x03
        case streamAbort = 0x04
    }

    private static let suiteECDSA: UInt8 = 0x01
    private static let frameVersion: UInt8 = 0x04
    private static let requestHeaderLength = 1 + 8 + 16 + 4
    private static let hkdfInfo = Data("ecdsa_encryption".utf8)
    private static let requestDomain = Data("nearai-e2ee-request-v4".utf8)
    private static let responseKeyDomain = Data("nearai-e2ee-response-key-v4".utf8)
    private static let responseDomain = Data("nearai-e2ee-response-v4".utf8)

    // MARK: Padding

    static func padmeLength(_ length: Int) -> Int {
        guard length > 1 else { return length }
        let e = Int.bitWidth - 1 - length.leadingZeroBitCount
        let s = Int.bitWidth - e.leadingZeroBitCount
        let z = e - s
        guard z > 0 else { return length }
        let mask = (1 << z) - 1
        return (length + mask) & ~mask
    }

    static func paddedLength(_ length: Int, minBlock: Int) -> Int {
        let padded = max(padmeLength(length), minBlock)
        let remainder = padded % minBlock
        return remainder == 0 ? padded : padded + minBlock - remainder
    }

    // MARK: Request

    static func requestAAD(reply: Data, endpoint: String, model: String, stream: Bool) -> Data {
        var aad = requestDomain
        aad.append(suiteECDSA)
        aad.append(canonicalPublicKey(reply))
        aad.append(0x00)
        aad.append(contentsOf: Array(endpoint.utf8))
        aad.append(0x00)
        aad.append(contentsOf: Array(model.utf8))
        aad.append(contentsOf: [0x00, stream ? 1 : 0])
        return aad
    }

    static func requestFrame(innerJSON: Data, unixSeconds: UInt64, requestNonce: Data) -> Data {
        var frame = Data([frameVersion])
        frame += bigEndian(unixSeconds)
        frame += requestNonce
        frame += bigEndian(UInt32(innerJSON.count))
        frame += innerJSON
        let total = paddedLength(frame.count, minBlock: requestMinBlock)
        frame += Data(count: total - frame.count)
        return frame
    }

    /// Seals the inner request JSON to the model enclave. `requestNonce`, `ephemeralSecret` and
    /// `nonce` exist for tests; leave them nil.
    static func sealRequest(
        innerJSON: Data,
        modelPublicKey: Data,
        reply: TEEReplyKey,
        model: String,
        stream: Bool,
        endpoint: String = chatEndpoint,
        now: Date = Date(),
        requestNonce: Data? = nil,
        ephemeralSecret: Data? = nil,
        nonce: Data? = nil
    ) throws -> TEESealedRequest {
        let requestNonce = try requestNonce ?? randomBytes(16)
        let frame = requestFrame(
            innerJSON: innerJSON, unixSeconds: UInt64(max(0, now.timeIntervalSince1970)), requestNonce: requestNonce
        )
        let ephemeral = try ephemeralSecret ?? randomSecret()
        let shared = try sharedSecret(secret: ephemeral, peer: modelPublicKey)
        let nonceBytes = try nonce ?? randomBytes(12)
        let sealed = try AES.GCM.seal(
            frame,
            using: requestKey(shared),
            nonce: AES.GCM.Nonce(data: nonceBytes),
            authenticating: requestAAD(reply: reply.publicKey, endpoint: endpoint, model: model, stream: stream)
        )
        var ciphertext = try publicKey(of: ephemeral)
        ciphertext.append(nonceBytes)
        ciphertext.append(sealed.ciphertext)
        ciphertext.append(sealed.tag)
        return TEESealedRequest(
            ciphertext: ciphertext,
            sharedSecret: shared,
            requestNonce: requestNonce
        )
    }

    /// The enclave's side of `sealRequest`; returns the inner JSON and the shared secret.
    static func openRequest(
        _ ciphertext: Data,
        modelSecret: Data,
        aad: Data
    ) throws -> (innerJSON: Data, unixSeconds: UInt64, requestNonce: Data, sharedSecret: Data) {
        guard ciphertext.count >= requestOverhead else { throw TEECipherError.malformedCiphertext }
        let bytes = Data(ciphertext)
        let shared = try sharedSecret(secret: modelSecret, peer: bytes.prefix(65))
        let frame = try openGCM(
            bytes.subdata(in: 77 ..< bytes.count), nonce: bytes.subdata(in: 65 ..< 77), key: requestKey(shared), aad: aad
        )
        guard frame.count >= requestHeaderLength, frame[0] == frameVersion else { throw TEECipherError.malformedFrame }
        let length = Int(readUInt32(frame, at: 25))
        let end = requestHeaderLength + length
        guard end <= frame.count, frame.count == paddedLength(end, minBlock: requestMinBlock),
            frame[end...].allSatisfy({ $0 == 0 })
        else { throw TEECipherError.malformedFrame }
        return (frame.subdata(in: requestHeaderLength ..< end), readUInt64(frame, at: 1), frame.subdata(in: 9 ..< 25), shared)
    }

    // MARK: Response

    static func responseKey(sharedSecret: Data, salt: Data, reply: Data, requestNonce: Data) -> SymmetricKey {
        var info = responseKeyDomain
        info.append(suiteECDSA)
        info.append(canonicalPublicKey(reply))
        info.append(0x00)
        info.append(requestNonce)
        return HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecret), salt: salt, info: info, outputByteCount: 32
        )
    }

    static func responseAAD(
        reply: Data,
        requestNonce: Data,
        salt: Data,
        endpoint: String,
        stream: Bool,
        kind: FrameKind,
        seq: UInt64,
        isFinal: Bool
    ) -> Data {
        var aad = responseDomain
        aad.append(suiteECDSA)
        aad.append(canonicalPublicKey(reply))
        aad.append(0x00)
        aad.append(requestNonce)
        aad.append(0x00)
        aad.append(salt)
        aad.append(0x00)
        aad.append(contentsOf: Array(endpoint.utf8))
        aad.append(contentsOf: [0x00, stream ? 1 : 0, 0x00, kind.rawValue, 0x00])
        aad.append(bigEndian(seq))
        aad.append(isFinal ? 1 : 0)
        return aad
    }

    /// The enclave's side of `TEEResponseOpener`, for tests.
    static func sealResponse(
        json: Data,
        key: SymmetricKey,
        salt: Data,
        aad: Data,
        nonce: Data? = nil
    ) throws -> Data {
        var frame = bigEndian(UInt32(json.count)) + json
        frame += Data(count: paddedLength(frame.count, minBlock: responseMinBlock) - frame.count)
        let nonceBytes = try nonce ?? randomBytes(12)
        let sealed = try AES.GCM.seal(frame, using: key, nonce: AES.GCM.Nonce(data: nonceBytes), authenticating: aad)
        return salt + nonceBytes + sealed.ciphertext + sealed.tag
    }

    static func unpadResponse(_ frame: Data) throws -> Data {
        guard frame.count >= 4 else { throw TEECipherError.malformedFrame }
        let length = Int(readUInt32(frame, at: 0))
        let end = 4 + length
        guard length > 0, end <= frame.count, frame.count == paddedLength(end, minBlock: responseMinBlock),
            frame[(frame.startIndex + end)...].allSatisfy({ $0 == 0 })
        else { throw TEECipherError.malformedFrame }
        return frame.subdata(in: (frame.startIndex + 4) ..< (frame.startIndex + end))
    }

    static func openGCM(_ body: Data, nonce: Data, key: SymmetricKey, aad: Data) throws -> Data {
        guard body.count >= 16 else { throw TEECipherError.malformedCiphertext }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: nonce), ciphertext: body.dropLast(16), tag: body.suffix(16)
            )
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw TEECipherError.authenticationFailed
        }
    }

    // MARK: secp256k1

    /// Accepts NEAR's 64-byte `signing_public_key` (no prefix) as well as 65-byte uncompressed keys.
    static func canonicalPublicKey(_ key: Data) -> Data {
        key.count == 64 ? Data([0x04]) + key : key
    }

    static func publicKey(of secret: Data) throws -> Data {
        let context = P256K.Context.rawRepresentation
        let seckey = [UInt8](secret)
        guard seckey.count == 32, secp256k1_ec_seckey_verify(context, seckey) == 1 else {
            throw TEECipherError.invalidKey
        }
        var point = secp256k1_pubkey()
        guard secp256k1_ec_pubkey_create(context, &point, seckey) == 1 else { throw TEECipherError.invalidKey }
        var out = [UInt8](repeating: 0, count: 65)
        var length = out.count
        guard secp256k1_ec_pubkey_serialize(
            context, &out, &length, &point, UInt32(SECP256K1_EC_UNCOMPRESSED)
        ) == 1, length == 65 else { throw TEECipherError.invalidKey }
        return Data(out)
    }

    /// The ECDH x-coordinate both sides key from.
    static func sharedSecret(secret: Data, peer: Data) throws -> Data {
        let context = P256K.Context.rawRepresentation
        let peerBytes = [UInt8](canonicalPublicKey(peer))
        var point = secp256k1_pubkey()
        guard peerBytes.count == 65, secp256k1_ec_pubkey_parse(context, &point, peerBytes, peerBytes.count) == 1 else {
            throw TEECipherError.invalidKey
        }
        let seckey = [UInt8](secret)
        guard seckey.count == 32 else { throw TEECipherError.invalidKey }
        var x = [UInt8](repeating: 0, count: 32)
        let copyX: secp256k1_ecdh_hash_function = { output, x32, _, _ in
            guard let output, let x32 else { return 0 }
            output.update(from: x32, count: 32)
            return 1
        }
        guard secp256k1_ecdh(context, &x, &point, seckey, copyX, nil) == 1 else { throw TEECipherError.invalidKey }
        return Data(x)
    }

    private static func requestKey(_ sharedSecret: Data) -> SymmetricKey {
        HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecret), salt: Data(), info: hkdfInfo, outputByteCount: 32
        )
    }

    static func randomSecret() throws -> Data {
        let context = P256K.Context.rawRepresentation
        for _ in 0 ..< 8 {
            let candidate = try randomBytes(32)
            if secp256k1_ec_seckey_verify(context, [UInt8](candidate)) == 1 { return candidate }
        }
        throw TEECipherError.randomUnavailable
    }

    static func randomBytes(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw TEECipherError.randomUnavailable
        }
        return Data(bytes)
    }

    // MARK: Bytes

    /// Lowercase hex; linear time for request bodies that can run to megabytes.
    static func hex(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8](repeating: 0, count: data.count * 2)
        for (i, byte) in data.enumerated() {
            out[2 * i] = digits[Int(byte >> 4)]
            out[2 * i + 1] = digits[Int(byte & 0x0F)]
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data.subdata(in: (data.startIndex + offset) ..< (data.startIndex + offset + 4))
            .reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        data.subdata(in: (data.startIndex + offset) ..< (data.startIndex + offset + 8))
            .reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// Opens one run's response frames: pins the salt from the first frame and derives the key once.
struct TEEResponseOpener: Sendable {
    let sharedSecret: Data
    let reply: Data
    let requestNonce: Data
    let endpoint: String
    let stream: Bool
    private var salt: Data?
    private var key: SymmetricKey?

    init(sealed: TEESealedRequest, reply: Data, endpoint: String = TEECipher.chatEndpoint, stream: Bool) {
        sharedSecret = sealed.sharedSecret
        requestNonce = sealed.requestNonce
        self.reply = reply
        self.endpoint = endpoint
        self.stream = stream
    }

    /// The decrypted inner JSON of one frame.
    mutating func open(_ hex: String, kind: TEECipher.FrameKind, seq: UInt64, isFinal: Bool) throws -> Data {
        guard let blob = Data(hexEncoded: hex), blob.count >= TEECipher.responseOverhead else {
            throw TEECipherError.malformedCiphertext
        }
        let frameSalt = blob.prefix(16)
        if let salt, salt != frameSalt { throw TEECipherError.authenticationFailed }
        let key =
            key
            ?? TEECipher.responseKey(sharedSecret: sharedSecret, salt: frameSalt, reply: reply, requestNonce: requestNonce)
        let aad = TEECipher.responseAAD(
            reply: reply, requestNonce: requestNonce, salt: frameSalt, endpoint: endpoint, stream: stream,
            kind: kind, seq: seq, isFinal: isFinal
        )
        let frame = try TEECipher.openGCM(blob.subdata(in: 28 ..< blob.count), nonce: blob.subdata(in: 16 ..< 28), key: key, aad: aad)
        let json = try TEECipher.unpadResponse(frame)
        salt = Data(frameSalt)
        self.key = key
        return json
    }
}
