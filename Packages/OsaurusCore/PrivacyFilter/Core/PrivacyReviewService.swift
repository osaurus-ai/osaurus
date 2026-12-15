//
//  PrivacyReviewService.swift
//  osaurus / PrivacyFilter
//
//  Main-actor singleton that bridges the pipeline's detection step to
//  the SwiftUI review sheet. The pipeline calls `review(...)`; if a
//  window has registered itself as the presenter, the call suspends
//  until the user picks Approve / Skip / Cancel / Always-Approve. If
//  nobody is registered, every detection auto-approves so background
//  callers (HTTP API, plugins, agent loops) don't deadlock waiting on
//  a UI that isn't there.
//
//  Registrations are keyed by an opaque `PresenterToken`. Each chat
//  window registers on appear and unregisters with the same token on
//  disappear. Because tokens identify the registration that's being
//  removed, a teardown can't accidentally clobber a registration that
//  another window took over in between — see the original bug where
//  closing a stale window silently swallowed reviews for the focused
//  one.
//

import Combine
import Foundation

/// Outcome of one review pass.
enum PrivacyReviewOutcome: Sendable {
    /// User approved (possibly with per-row tweaks). Carries the list
    /// the pipeline should substitute. Same shape and length as the
    /// input list with `approved` flags reflecting the user's choice.
    case approved([DetectedEntity])
    /// User canceled — the send should be aborted upstream.
    case canceled
    /// Fail-closed block for a non-interactive caller: the request
    /// origin can't drive the review sheet (HTTP API, plugin, P2P — or
    /// no presenter is registered at all) and
    /// `requireReviewForNonInteractive` is on. Distinct from
    /// `.canceled` so the pipeline can surface a typed, actionable
    /// error to the API client instead of an ambiguous cancel.
    case blockedNonInteractive
}

/// Opaque handle returned by `registerPresenter`. The chat window
/// retains it and passes it back to `unregisterPresenter(_:)` so the
/// service can drop only this specific registration.
struct PresenterToken: Hashable, Sendable {
    fileprivate let id: UUID
}

@MainActor
final class PrivacyReviewService {
    static let shared = PrivacyReviewService()

    private struct Registration {
        let token: PresenterToken
        let closure: (RedactionReviewState) -> Void
        /// Whether this window holds the conversation a review is for.
        let owns: (String) -> Bool
    }

    /// Every live registration, oldest first. Older ones stay around so
    /// their tokens can still be cleared without affecting the others.
    private var registrations: [Registration] = []

    /// The window that should show a review for `scopeId`: the most
    /// recent registration that holds that conversation, else the most
    /// recent registration of all.
    private func presenter(for scopeId: String) -> Registration? {
        registrations.last(where: { $0.owns(scopeId) }) ?? registrations.last
    }

    /// Open review states by id, so a cancellation handler running on
    /// some other Task can route a cancel to the right state.
    private var openStates: [UUID: RedactionReviewState] = [:] {
        didSet { publishAwaitingScopes() }
    }

    /// Privacy scopes with a review waiting on a person, on this Mac or a
    /// paired phone. A run in one of these is not stuck, however long the
    /// person takes.
    let awaitingScopes = CurrentValueSubject<Set<String>, Never>([])

    func isAwaitingReview(scopeId: String) -> Bool {
        awaitingScopes.value.contains(scopeId)
    }

    private func publishAwaitingScopes() {
        let scopes = Set(openStates.values.map(\.sessionId)).union(remoteStates.values.map(\.sessionId))
        if scopes != awaitingScopes.value { awaitingScopes.send(scopes) }
    }

    private init() {}

    /// Register the chat window's sheet-presenting closure. The
    /// closure receives a fully-populated `RedactionReviewState`
    /// (already bound to a continuation); the window assigns it to a
    /// `@Published var` so SwiftUI's `.sheet(item:)` picks it up.
    ///
    /// Returns a token the caller MUST hold and pass to
    /// `unregisterPresenter(_:)` on teardown — discarding it leaks the
    /// registration and forces a stale closure to keep capturing the
    /// window state forever.
    ///
    /// `owns` reports whether the window holds a conversation (by privacy
    /// scope id) so a review opens over the chat it belongs to.
    func registerPresenter(
        owns: @escaping (String) -> Bool = { _ in false },
        _ closure: @escaping (RedactionReviewState) -> Void
    ) -> PresenterToken {
        let token = PresenterToken(id: UUID())
        registrations.append(Registration(token: token, closure: closure, owns: owns))
        // A phone's review waiting on a chat this window opens (its toast clicked): shown here too.
        for state in remoteStates.values.sorted(by: { $0.id.uuidString < $1.id.uuidString })
        where owns(state.sessionId) && !state.resolved {
            closure(state)
        }
        return token
    }

    /// A review waiting on the phone, also shown in a Mac window that holds its chat: either can answer, and the
    /// other's card or sheet closes (`resolved`). Only the phone had it, so the Mac's toast led to a chat with
    /// nothing to answer, and a phone that didn't show it left the send waiting until stopped.
    private func offerOnThisMac(_ state: RedactionReviewState) {
        registrations.last { $0.owns(state.sessionId) }?.closure(state)
    }

    /// The name the review sheet shows for the provider a send is bound
    /// for. The managed router reads as Osaurus Cloud.
    static func providerDisplayName(_ providerId: UUID?) -> String? {
        guard let providerId,
            let provider = RemoteProviderManager.shared.configuration.providers.first(where: { $0.id == providerId })
        else { return nil }
        if provider.providerType == .osaurusRouter { return L("Osaurus Cloud") }
        return provider.name
    }

    /// Clear a previously registered presenter by token. Other
    /// registrations remain intact — fixes the original "second window
    /// closes and silently disables review for the first" bug.
    func unregisterPresenter(_ token: PresenterToken) {
        registrations.removeAll { $0.token == token }
    }

    /// Ask the presenter for this conversation to confirm the detection
    /// list. The pipeline has already redacted everything the
    /// conversation's policy, category answers and origin settings let
    /// it redact without asking; what arrives here needs a person.
    /// With no presenter (or a non-interactive caller) the send fails
    /// closed or auto-approves per `requireReviewForNonInteractive`.
    ///
    /// `allowInteractive` is the request-origin gate: HTTP API,
    /// plugin, and P2P callers pass `false` so a registered chat-window
    /// presenter is NEVER used for a request the user didn't send from
    /// that window. Without this, a server-origin request would pop
    /// the review sheet over an unrelated chat and suspend the HTTP
    /// response until the user notices — the client just hangs. Those
    /// callers take the same fail-closed / opt-out branch as the
    /// no-presenter case.
    func review(
        detections: [DetectedEntity],
        sessionId: String,
        allowInteractive: Bool = true,
        allowRemote: Bool = false,
        providerId: UUID? = nil
    ) async -> PrivacyReviewOutcome {
        // Short circuit: nothing to review.
        if detections.isEmpty {
            return .approved(detections)
        }

        let configSnapshot = PrivacyFilterStore.snapshot()

        // The owner's paired phone is a real pair of eyes, just not this
        // window: hand it the review instead of failing closed (§19).
        if !allowInteractive, allowRemote {
            print("[PrivacyReview] handing \(detections.count) item(s) to the owner's remote client for session \(sessionId)")
            return await reviewRemotely(detections: detections, sessionId: sessionId)
        }

        guard allowInteractive, let presenter = presenter(for: sessionId)?.closure else {
            // No usable UI — either the caller is non-interactive
            // (HTTP API, plugin, P2P: `allowInteractive == false`) or
            // no presenter is registered. Two paths:
            //
            //   * `requireReviewForNonInteractive == true` (default): a
            //     background caller (HTTP `/chat/completions`, plugin
            //     agent, headless tool) tried to ship PII through the
            //     filter. With no UI to confirm, block the send with
            //     `.blockedNonInteractive` — the pipeline lifts it into
            //     a typed error instead of silently auto-approving.
            //     This is the fail-closed posture documented in
            //     `docs/PRIVACY_FILTER.md`.
            //
            //   * otherwise (power user opt-out): auto-approve so the
            //     send proceeds — same legacy behaviour as before this
            //     flag landed.
            if configSnapshot.requireReviewForNonInteractive {
                let cause =
                    allowInteractive
                    ? "no review presenter is registered"
                    : "request origin is non-interactive"
                print(
                    "[PrivacyFilter] BLOCKING non-interactive send: \(detections.count) detection(s) but \(cause)."
                )
                return .blockedNonInteractive
            }
            print("[PrivacyReview] auto-approved \(detections.count) item(s): no reviewer and non-interactive review is not required")
            return .approved(detections)
        }

        let state = RedactionReviewState(
            detections: detections,
            sessionId: sessionId,
            providerName: Self.providerDisplayName(providerId)
        )
        // Hydrated here (not in init) because `SessionRedactionStore`
        // is actor-isolated and we already have an awaiting context.
        // A review only happens under `ask`, so that is the starting
        // value; the footer picker changes it for later sends.
        state.initialPolicy = await SessionRedactionStore.shared.effectivePolicy(sessionId, config: configSnapshot)
        let stateId = state.id
        openStates[stateId] = state
        print("[PrivacyReview] showing the Mac review sheet \(stateId) for \(detections.count) item(s)")

        // `withTaskCancellationHandler` lets us forward `Task.cancel()`
        // (e.g. the Stop button) into a `.canceled` resolution. Without
        // this, hitting Stop while the sheet is open would cancel the
        // awaiting Task but leave the continuation suspended forever —
        // and the sheet visible. The `onCancel` closure runs on
        // whichever executor the canceller is on, so we route through
        // a `@Sendable`-safe Task that hops to the main actor and
        // dispatches via the singleton (Swift 6 doesn't let us capture
        // a task-isolated `self` into a main-actor Task closure
        // without sendability headaches).
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<PrivacyReviewOutcome, Never>) in
                state.onResolve = { outcome in
                    Task { @MainActor in
                        PrivacyReviewService.shared.clearOpenState(id: stateId)
                    }
                    cont.resume(returning: outcome)
                }
                presenter(state)
            }
        } onCancel: {
            Task { @MainActor in
                PrivacyReviewService.shared.cancelOpenState(id: stateId)
            }
        }
    }


    // MARK: - Remote review (Osaurus Connect)

    /// One review a paired phone can answer (docs/MOBILE_PROTOCOL.md §19).
    struct RemoteReview: Sendable {
        let id: UUID
        let sessionId: String
        let items: [Item]

        struct Item: Sendable {
            let id: UUID
            /// `person | email | phone | address | url | date | accountNumber | secret`
            let category: String
            /// The detected text. It goes to the user's own phone inside the
            /// Secure Channel — the point of the review is that the user sees
            /// exactly what would otherwise reach the provider.
            let original: String
            /// What replaces it if approved, e.g. `[PERSON_1]`.
            let placeholder: String
        }
    }

    /// Reviews waiting on a remote answer, oldest first.
    private var remoteStates: [UUID: RedactionReviewState] = [:] {
        didSet { publishAwaitingScopes() }
    }

    var remoteReviews: [RemoteReview] {
        remoteStates.values
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { state in
                RemoteReview(
                    id: state.id,
                    sessionId: state.sessionId,
                    items: state.entities.map { entity in
                        RemoteReview.Item(
                            id: entity.id,
                            category: entity.category.rawValue,
                            original: entity.original,
                            placeholder: entity.placeholder.token
                        )
                    }
                )
            }
    }

    /// Answers a review from a paired phone. `redactedIds` are the items to
    /// replace with placeholders; anything omitted is sent as-is, exactly as
    /// unticking a row in the Mac's sheet does. Returns false when the id is
    /// unknown — already answered, or the run ended.
    @discardableResult
    func resolveRemotely(id: UUID, redactedIds: Set<UUID>, attention: AttentionResolution? = nil) -> Bool {
        guard let state = remoteStates[id] else {
            print("[PrivacyReview] phone answered review \(id), but it is no longer pending")
            return false
        }
        // Detections the attention item couldn't list are never sent as-is.
        let unseen = Set(state.entities.map(\.id)).subtracting(listed[id] ?? Set(state.entities.map(\.id)))
        let redacted = redactedIds.union(unseen)
        print("[PrivacyReview] phone answered review \(id): redact \(redacted.intersection(Set(state.entities.map(\.id))).count) of \(state.entities.count)")
        remoteStates.removeValue(forKey: id)
        listed.removeValue(forKey: id)
        for entity in state.entities {
            state.setApproval(entity, to: redacted.contains(entity.id))
        }
        AttentionCenter.shared.resolve(id: id, with: attention ?? Self.phoneAnswer(.approved))
        AttentionProducers.endWaiting(itemId: id)
        state.confirm()
        return true
    }

    private static func phoneAnswer(_ outcome: AttentionResolution.Outcome) -> AttentionResolution {
        AttentionResolution(outcome: outcome, surface: .phone, decidedBy: .ownerDevice(L("Your iPhone")))
    }

    /// Cancels a review from a paired phone: the send is aborted, nothing
    /// reaches the provider.
    @discardableResult
    func cancelRemotely(id: UUID, attention: AttentionResolution? = nil) -> Bool {
        guard let state = remoteStates[id] else {
            print("[PrivacyReview] phone cancelled review \(id), but it is no longer pending")
            return false
        }
        print("[PrivacyReview] phone cancelled review \(id)")
        remoteStates.removeValue(forKey: id)
        listed.removeValue(forKey: id)
        AttentionCenter.shared.resolve(id: id, with: attention ?? Self.phoneAnswer(.denied))
        AttentionProducers.endWaiting(itemId: id)
        state.cancel()
        return true
    }

    /// Detections each remote review's attention item lists, by review id.
    private var listed: [UUID: Set<UUID>] = [:]

    /// Puts a remote review in the attention feed, where the device the run
    /// is for answers it: approve with the detections to redact (all when
    /// it doesn't say), or deny to stop the send.
    private func raiseAttention(for state: RedactionReviewState) {
        let id = state.id
        let rows: [[String: Any]] = state.entities.map { entity in
            [
                "id": entity.id.uuidString,
                "category": entity.category.rawValue,
                "original": entity.original,
                "placeholder": entity.placeholder.token,
            ]
        }
        let detail = AttentionDetail.encode(["items": rows], listKey: "items")
        let shown = (detail.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["items"]
            as? [[String: Any]] ?? [])
            .compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) }
        listed[id] = Set(shown)
        var item = AttentionProducers.item(
            id: id,
            kind: .privacyReview,
            title: L("Review what's sent to the model?"),
            body: state.entities.count == 1
                ? L("The Privacy Filter found 1 item.") : L("The Privacy Filter found \(state.entities.count) items.")
        )
        item.detail = detail
        // The review's own scope: the root chat, shared with every helper it starts. The producer names the current
        // session, a helper's own id inside a delegated run, which no chat on the iPhone matches, so the card never
        // showed and the run waited for good.
        if let scope = UUID(uuidString: state.sessionId) { item.sessionId = scope }
        AttentionProducers.beginWaiting(itemId: id, step: L("Waiting for privacy review"))
        AttentionCenter.shared.raise(item) { resolution in
            let service = PrivacyReviewService.shared
            guard resolution.isGrant else {
                service.cancelRemotely(id: id, attention: resolution)
                return
            }
            let all = Set(state.entities.map(\.id))
            let chosen = resolution.redact.map { Set($0.compactMap(UUID.init(uuidString:))) } ?? all
            service.resolveRemotely(id: id, redactedIds: chosen, attention: resolution)
        }
    }

    /// Suspends until the paired phone answers, the way the chat window's
    /// sheet suspends until the user presses a button. Used only when the
    /// request came from the owner's own phone (`allowRemote`), so a random
    /// HTTP caller still fails closed.
    private func reviewRemotely(
        detections: [DetectedEntity],
        sessionId: String
    ) async -> PrivacyReviewOutcome {
        let state = RedactionReviewState(detections: detections, sessionId: sessionId)
        let stateId = state.id
        remoteStates[stateId] = state
        raiseAttention(for: state)
        print("[PrivacyReview] remote review \(stateId) parked for session \(sessionId): \(detections.count) item(s), waiting on the phone")
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<PrivacyReviewOutcome, Never>) in
                state.onResolve = { outcome in
                    Task { @MainActor in
                        PrivacyReviewService.shared.clearRemoteState(id: stateId)
                    }
                    cont.resume(returning: outcome)
                }
                // Once it can be answered: a Mac window that answers at once still ends the wait.
                offerOnThisMac(state)
            }
        } onCancel: {
            Task { @MainActor in
                PrivacyReviewService.shared.cancelRemoteState(id: stateId)
            }
        }
    }

    private func cancelRemoteState(id: UUID) {
        if remoteStates[id] != nil {
            print("[PrivacyReview] remote review \(id) cancelled: its run was cancelled (client hung up or the run was stopped)")
        }
        AttentionCenter.shared.resolve(id: id, with: AttentionProducers.abandoned)
        AttentionProducers.endWaiting(itemId: id)
        remoteStates[id]?.cancel()
    }

    private func clearRemoteState(id: UUID) {
        remoteStates.removeValue(forKey: id)
        listed.removeValue(forKey: id)
        AttentionCenter.shared.retract(id: id)
        AttentionProducers.endWaiting(itemId: id)
    }

    /// Resolve a still-open review state as `.canceled`. Invoked from
    /// the `withTaskCancellationHandler` onCancel branch when the
    /// awaiting Task is cancelled (e.g. user tapped the Stop button
    /// while the sheet was open). Idempotent — the state's own
    /// resolution flag short-circuits any redundant resolve, so
    /// multi-firing this is safe.
    private func cancelOpenState(id: UUID) {
        openStates[id]?.cancel()
    }

    /// Remove a resolved state from the open registry. Called by the
    /// state's `onResolve` so the cancellation handler routing above
    /// no-ops once the user picked a button.
    private func clearOpenState(id: UUID) {
        openStates.removeValue(forKey: id)
    }
}
