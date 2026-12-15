//
//  TEEVerificationCenter.swift
//  osaurus
//
//  Per-message verification state for end-to-end encrypted turns, keyed by the
//  router request id stamped on the assistant turn's billing summary. The v4
//  response encryption already proves the reply came from the attested key; a
//  turn is "verified" once the model enclave's signed receipt also covers the
//  exact request and response bytes.
//

import Foundation
import os

private let teeLogger = Logger(subsystem: "ai.osaurus", category: "tee")

enum TEEMessageVerification: Equatable, Sendable {
    case verifying
    case verified(tcbStatus: String, upstreamModel: String)
    case failed(String)
}

@MainActor
final class TEEVerificationCenter: ObservableObject {
    static let shared = TEEVerificationCenter()

    @Published private(set) var states: [String: TEEMessageVerification] = [:]
    /// Upstream models whose latest turn went out unencrypted because the
    /// encrypted route failed before any output. Cleared by the next turn
    /// that completes encrypted.
    @Published private(set) var plaintextFallbacks: Set<String> = []
    private var order: [String] = []
    private let capacity = 512

    func state(for requestId: String?) -> TEEMessageVerification? {
        requestId.flatMap { states[$0] }
    }

    func setFellBack(_ fellBack: Bool, upstreamModel: String) {
        guard plaintextFallbacks.contains(upstreamModel) != fellBack else { return }
        if fellBack {
            plaintextFallbacks.insert(upstreamModel)
        } else {
            plaintextFallbacks.remove(upstreamModel)
        }
    }

    func set(_ state: TEEMessageVerification, for requestId: String) {
        if states[requestId] == nil {
            order.append(requestId)
            if order.count > capacity { states[order.removeFirst()] = nil }
        }
        states[requestId] = state
    }

    /// Signs and sends a router request.
    nonisolated static let signedFetch: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
        var request = request
        try await OsaurusRouterAuthSigner().sign(request: &request)
        return try await URLSession.shared.data(for: request)
    }

    /// Fetches and checks the receipt for a completed encrypted stream.
    nonisolated static func verifyReceipt(
        _ completion: TEEStreamDecoder.Completion,
        session: TEEChatSession,
        provider: RemoteProvider,
        fetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = signedFetch,
        retryDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(3), .seconds(4)]
    ) async {
        let key = completion.requestId ?? completion.upstreamId
        await shared.set(.verifying, for: key)
        await shared.setFellBack(false, upstreamModel: session.upstreamModel)
        let result: TEEMessageVerification
        do {
            let record = try await fetchReceipt(
                id: completion.upstreamId, provider: provider, fetch: fetch, retryDelays: retryDelays)
            try TEEReceiptVerifier.verify(
                record: record,
                requestBody: completion.requestBody,
                responseBytes: completion.responseBytes,
                attestation: session.attestation
            )
            result = .verified(tcbStatus: session.attestation.model.tcbStatus, upstreamModel: session.upstreamModel)
        } catch is CancellationError {
            return
        } catch {
            teeLogger.error("receipt for \(completion.upstreamId, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            result = .failed(String(describing: error))
        }
        await shared.set(result, for: key)
    }

    nonisolated private static func fetchReceipt(
        id: String,
        provider: RemoteProvider,
        fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse),
        retryDelays: [Duration]
    ) async throws -> Data {
        let path = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? id
        guard let url = TEEChatTransport.teeURL(provider: provider, path: "/signature/\(path)") else {
            throw URLError(.badURL)
        }
        var attempt = 0
        while true {
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await fetch(request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 { return data }
            // NEAR stores the signature shortly after the stream ends.
            guard status == 404, attempt < retryDelays.count else {
                throw TEEReceiptFetchError(status: status)
            }
            try await Task.sleep(for: retryDelays[attempt])
            attempt += 1
        }
    }
}

struct TEEReceiptFetchError: Error, CustomStringConvertible {
    let status: Int
    var description: String { "receipt unavailable (HTTP \(status))" }
}
