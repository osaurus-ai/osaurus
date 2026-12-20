//
//  RemoteSecretPromptQueue.swift
//  osaurus
//
//  `sandbox_secret_set` without a value asks the user for the secret. In a
//  Mac chat the chat view intercepts the tool's prompt marker and shows
//  SecretPromptOverlay; a run from the 6-digit-paired phone never passes
//  through that view, so the tool parks the request here instead. That
//  phone no longer has a route to send the value, so the request ends when
//  it is dismissed in the attention feed, the run stops, or it times out.
//

import Foundation

@MainActor
final class RemoteSecretPromptQueue {
    static let shared = RemoteSecretPromptQueue()

    struct Request: Sendable {
        let id: UUID
        let key: String
        let description: String
        let instructions: String
    }

    private(set) var pending: [Request] = []
    private var continuations: [UUID: CheckedContinuation<String?, Never>] = [:]
    private var timeouts: [UUID: Task<Void, Never>] = [:]

    private init() {}

    /// Suspends until the request is dismissed, the run is cancelled, or
    /// `timeout` passes (nil).
    func request(
        key: String,
        description: String,
        instructions: String,
        timeout: Duration = .seconds(300)
    ) async -> String? {
        let request = Request(id: UUID(), key: key, description: description, instructions: instructions)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                continuations[request.id] = continuation
                pending.append(request)
                let id = request.id
                AttentionProducers.beginWaiting(itemId: id, step: L("Waiting for a secret"))
                AttentionCenter.shared.raise(
                    AttentionProducers.item(
                        id: id,
                        kind: .secretRequest,
                        title: L("An agent needs \(key)"),
                        body: description,
                        hasInlineCard: false
                    )
                ) { [weak self] resolution in
                    self?.settle(id: id, value: nil, attention: resolution)
                }
                timeouts[request.id] = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    self?.settle(
                        id: request.id,
                        value: nil,
                        attention: AttentionResolution(outcome: .timedOut, surface: .system)
                    )
                }
            }
        } onCancel: {
            Task { @MainActor in
                RemoteSecretPromptQueue.shared.settle(id: request.id, value: nil, attention: AttentionProducers.abandoned)
            }
        }
    }

    @discardableResult
    fileprivate func settle(id: UUID, value: String?, attention: AttentionResolution) -> Bool {
        guard let continuation = continuations.removeValue(forKey: id) else { return false }
        pending.removeAll { $0.id == id }
        timeouts.removeValue(forKey: id)?.cancel()
        AttentionCenter.shared.settleFromProducer(id: id, with: attention)
        AttentionProducers.endWaiting(itemId: id)
        continuation.resume(returning: value)
        return true
    }

}
