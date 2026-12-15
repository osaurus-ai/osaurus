//
//  TEEReceiptVerifier.swift
//  osaurus
//
//  Checks NEAR AI's signature record for an encrypted completion: the signed text must name the
//  model and the exact request and response bytes on the wire, and the EIP-191 signer must be the
//  attested model key the request was encrypted to. Gateway-signed receipts are refused.
//

import CryptoKit
import Foundation

enum TEEReceiptError: Error, Equatable, CustomStringConvertible {
    case malformed
    case notModelSigned
    case unexpectedText
    case signerMismatch

    var description: String {
        switch self {
        case .malformed: return "malformed signature record"
        case .notModelSigned: return "the receipt is not signed by the model enclave"
        case .unexpectedText: return "the receipt does not cover this request and response"
        case .signerMismatch: return "the receipt is not signed by the attested key"
        }
    }
}

enum TEEReceiptVerifier {
    /// - Parameters:
    ///   - record: the JSON body of `GET /v1/tee/signature/:id`.
    ///   - requestBody: the exact `upstream_body` bytes sent.
    ///   - responseBytes: every response byte before the router's trailer.
    static func verify(
        record: Data,
        requestBody: Data,
        responseBytes: Data,
        attestation: TEEVerifiedAttestation
    ) throws {
        guard let json = try? JSONSerialization.jsonObject(with: record) as? [String: Any],
            let text = json["text"] as? String,
            let signatureHex = json["signature"] as? String,
            let signature = Data(hexEncoded: signatureHex.hasPrefix("0x") ? String(signatureHex.dropFirst(2)) : signatureHex),
            signature.count == 65
        else { throw TEEReceiptError.malformed }
        if let kind = json["signature_kind"] as? String, kind != "provider_tee" { throw TEEReceiptError.notModelSigned }

        let expected = "\(attestation.upstreamModel):\(sha256Hex(requestBody)):\(sha256Hex(responseBytes))"
        guard text == expected else { throw TEEReceiptError.unexpectedText }
        guard let recovered = try? recoverAddress(
            payload: Data(text.utf8), signature: signature, domainPrefix: "Ethereum Signed Message"
        ), recovered.lowercased() == attestation.model.address.lowercased() else { throw TEEReceiptError.signerMismatch }
    }

    static func sha256Hex(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).hexEncodedString
    }
}
