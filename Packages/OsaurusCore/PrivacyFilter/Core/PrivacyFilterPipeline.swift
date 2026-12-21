//
//  PrivacyFilterPipeline.swift
//  osaurus / PrivacyFilter
//
//  Glue between `RemoteProviderService` and the rest of the
//  PrivacyFilter module. The pipeline:
//
//    1. `applyOutbound`: read the config + per-provider toggle, decide
//       whether to filter; fetch the conversation's `RedactionMap` (or
//       mint one); run detection over every scrubbable string in the
//       message history; present the review sheet (when a UI presenter
//       is registered with `PrivacyReviewService`); return the scrubbed
//       messages + a non-nil map when filtering happened.
//
//       Cancel contract: if the user dismisses the review sheet, the
//       pipeline throws `PrivacyFilterPipelineError.reviewCanceled`.
//       Callers (`RemoteProviderService`) catch that error and abort
//       the request without firing HTTP. This replaces the older
//       `([], map)` sentinel which silently sent malformed empty
//       requests when ignored.
//
//    2. `wrapInboundStream`: pass-through if `map` is nil; otherwise
//       splice a `StreamingUnscrubber` between the upstream chunks and
//       the consumer.
//
//    3. `unscrubInbound`: one-shot version for non-streaming responses
//       (and tool-call argument JSON).
//
//  Fail-CLOSED end-to-end: every write path that could leak PII
//  must throw rather than silently degrade. Concretely:
//
//    * Engine missing / lazy-load failed →
//      `PrivacyFilterPipelineError.engineUnavailable`. We do NOT
//      pass the original messages through; the caller (and the
//      chat layer) must surface an actionable error pointing at
//      Settings → Privacy.
//    * Scrub returned no changes when the user approved entities →
//      `PrivacyFilterPipelineError.scrubNoOp(approvedCount:)`.
//      Catches a regression where `applyingScrub` is fed an empty
//      substitution map.
//    * Post-scrub leak scan re-detects regex categories AND
//      ML-only originals in the scrubbed payload → `scrubLeaked`.
//      The ML re-scan covers `Send anyway` semantics: skipping a
//      person/address/secret entity still blocks the send, since
//      the post-scrub invariant uses the model not just regex.
//    * Non-interactive caller (HTTP, plugin, P2P — by request
//      source, or any caller with no review presenter) with
//      `requireReviewForNonInteractive` enabled →
//      `PrivacyReviewService.review` returns
//      `.blockedNonInteractive`, which the pipeline lifts into the
//      typed `reviewRequiresInteractive` error (422 on the wire).
//      Non-UI origins never suspend on the review sheet, even when
//      a chat window has a presenter registered.
//
//  Inbound paths (`wrapInboundStream` / `unscrubInbound`) are
//  separately documented but the same rule applies: never let a
//  placeholder ship to a local tool / consumer; if unscrubbing
//  fails for an unknown token we leave it literal (see
//  `StreamingUnscrubber`'s "Hallucinated placeholder policy").
//
//  Settings UI guards against ever flipping the master toggle on
//  while the engine is unloaded, so the `engineUnavailable` branch
//  is reserved for transient post-install errors (e.g. on-disk
//  bundle deleted out from under us by L2's "Remove" button).
//

import Foundation
import os

/// Errors thrown by the privacy pipeline. Distinct error type so chat
/// layer can distinguish a privacy cancel from a network failure and
/// avoid surfacing the user-facing "Error: …" bubble.
enum PrivacyFilterPipelineError: Error, Equatable, LocalizedError {
    /// User dismissed the redaction review sheet (or the awaiting
    /// task was cancelled while suspended on it). The caller must
    /// abort the send without contacting the provider.
    case reviewCanceled

    /// Filter is enabled for this provider but we can't actually
    /// scrub — engine isn't loaded, lazy-load failed, or detection
    /// threw. Fail-CLOSED: a privacy feature must never silently send
    /// unscrubbed text just because the model couldn't run. The
    /// caller surfaces a clear error to the user instead.
    case engineUnavailable(String)

    /// Detection succeeded and the user approved entities, but
    /// `applyingScrub` produced zero substitutions. Almost certainly
    /// a wiring bug (entity.original doesn't match the wire text).
    /// We surface this rather than ship unscrubbed text on a privacy
    /// feature that the user explicitly enabled.
    case scrubNoOp(approvedCount: Int)
    /// Signed provider reasoning is immutable; redact neither its text nor
    /// signature. Refuse the send if an approved redaction would alter it.
    case signedReasoningRedactionUnsupported

    /// Post-scrub invariant tripped: at least one PII pattern still
    /// matches in the outbound payload after substitution. The
    /// payload counts (NOT the raw matches) are surfaced to the user
    /// so they can see *what* leaked at a glance without the value
    /// ever leaving this process. Send is blocked.
    case scrubLeaked(categoryCounts: [EntityCategory: Int])

    /// A non-interactive caller (HTTP API, plugin, P2P) hit fresh PII
    /// detections while `requireReviewForNonInteractive` is on. There
    /// is no legitimate way to drive the review sheet for a request
    /// the user didn't send from the chat window, so the send is
    /// blocked with an actionable message instead of hanging the
    /// client on a sheet (or silently auto-approving).
    case reviewRequiresInteractive(detectionCount: Int)

    var errorDescription: String? {
        switch self {
        case .reviewCanceled:
            return "Privacy Filter: review canceled."
        case .engineUnavailable(let detail):
            return
                "Privacy Filter is enabled but the on-device model isn't available: \(detail). Open Settings → Privacy to re-download, or disable the filter to send without redaction."
        case .scrubNoOp(let count):
            return count == 1
                ? "Privacy Filter: 1 approved redaction didn't apply (substitution mismatch). The message was not sent. This is a bug — please report."
                : "Privacy Filter: \(count) approved redactions didn't apply (substitution mismatch). The message was not sent. This is a bug — please report."
        case .signedReasoningRedactionUnsupported:
            return "Privacy Filter cannot redact signed provider reasoning without invalidating its signature. The message was not sent. Start a new conversation or change the privacy setting explicitly."
        case .scrubLeaked(let counts):
            return Self.formatScrubLeaked(categoryCounts: counts)
        case .reviewRequiresInteractive(let count):
            return count == 1
                ? "Privacy Filter detected 1 item of PII in this request. Non-interactive requests (HTTP API, plugins) cannot show the review sheet, so the send was blocked. Approve redactions in the Osaurus chat first, disable 'Require review for non-interactive requests' in Settings → Privacy, or disable the filter for this provider."
                : "Privacy Filter detected \(count) items of PII in this request. Non-interactive requests (HTTP API, plugins) cannot show the review sheet, so the send was blocked. Approve redactions in the Osaurus chat first, disable 'Require review for non-interactive requests' in Settings → Privacy, or disable the filter for this provider."
        }
    }

    /// Stable machine-readable code surfaced through HTTP error
    /// envelopes. API clients can switch on this to render a
    /// privacy-specific UI instead of treating the block as a
    /// generic 500.
    var httpErrorCode: String {
        switch self {
        case .reviewCanceled: return "privacy_filter_review_canceled"
        case .engineUnavailable: return "privacy_filter_engine_unavailable"
        case .scrubNoOp: return "privacy_filter_scrub_no_op"
        case .signedReasoningRedactionUnsupported: return "privacy_filter_signed_reasoning_unsupported"
        case .scrubLeaked: return "privacy_filter_scrub_leaked"
        case .reviewRequiresInteractive: return "privacy_filter_review_required"
        }
    }

    /// HTTP-status hint for callers that want to map the privacy
    /// pipeline error to a non-200 envelope. Most are 422 (the
    /// request was understood but couldn't be processed safely);
    /// `engineUnavailable` is 503 to signal "retry later when the
    /// model is loaded."
    var httpStatus: Int {
        switch self {
        case .reviewCanceled: return 499  // client-closed-request analog
        case .engineUnavailable: return 503
        case .scrubNoOp, .scrubLeaked, .signedReasoningRedactionUnsupported, .reviewRequiresInteractive: return 422
        }
    }

    /// Format the leak-report string from category counts. Splits out
    /// so tests can exercise the pluralization without manufacturing
    /// a thrown error. Categories render in a stable order so the
    /// message text is reproducible for screenshots / bug reports.
    static func formatScrubLeaked(
        categoryCounts: [EntityCategory: Int]
    ) -> String {
        let order: [EntityCategory] = [
            .phone, .email, .url, .accountNumber,
            .address, .person, .date, .secret,
        ]
        var parts: [String] = []
        for category in order {
            guard let count = categoryCounts[category], count > 0 else { continue }
            parts.append(localizedCount(count, for: category))
        }
        // Stragglers (shouldn't happen but defends against new
        // categories slotted in without updating `order`).
        for (category, count) in categoryCounts
        where !order.contains(category) && count > 0 {
            parts.append(localizedCount(count, for: category))
        }
        let joined = joinWithAnd(parts)
        let label = joined.isEmpty ? "redactable PII" : joined
        let prefix = String(
            localized: "privacy.error.scrubLeaked.prefix",
            bundle: .module
        )
        let suffix = String(
            localized: "privacy.error.scrubLeaked.suffix",
            bundle: .module
        )
        return "\(prefix) \(label) \(suffix)"
    }

    /// "1 phone number" / "2 phone numbers" — localized via a key
    /// shaped like `privacy.error.scrubLeaked.phone %lld`, picked up
    /// by xcstrings as a plural-bearing string through Swift's
    /// `String(localized:)` interpolation API (the same pattern used
    /// for `privacy.preview.header %lld`).
    private static func localizedCount(_ count: Int, for category: EntityCategory) -> String {
        let rendered: String
        let keyPrefix: String
        switch category {
        case .phone:
            rendered = String(
                localized: "privacy.error.scrubLeaked.phone \(count)",
                bundle: .module
            )
            keyPrefix = "privacy.error.scrubLeaked.phone"
        case .email:
            rendered = String(
                localized: "privacy.error.scrubLeaked.email \(count)",
                bundle: .module
            )
            keyPrefix = "privacy.error.scrubLeaked.email"
        case .url:
            rendered = String(
                localized: "privacy.error.scrubLeaked.url \(count)",
                bundle: .module
            )
            keyPrefix = "privacy.error.scrubLeaked.url"
        case .accountNumber:
            rendered = String(
                localized: "privacy.error.scrubLeaked.accountNumber \(count)",
                bundle: .module
            )
            keyPrefix = "privacy.error.scrubLeaked.accountNumber"
        case .address:
            rendered = String(
                localized: "privacy.error.scrubLeaked.address \(count)",
                bundle: .module
            )
            keyPrefix = "privacy.error.scrubLeaked.address"
        case .person:
            rendered = String(
                localized: "privacy.error.scrubLeaked.person \(count)",
                bundle: .module
            )
            keyPrefix = "privacy.error.scrubLeaked.person"
        case .date:
            rendered = String(
                localized: "privacy.error.scrubLeaked.date \(count)",
                bundle: .module
            )
            keyPrefix = "privacy.error.scrubLeaked.date"
        case .secret:
            rendered = String(
                localized: "privacy.error.scrubLeaked.secret \(count)",
                bundle: .module
            )
            keyPrefix = "privacy.error.scrubLeaked.secret"
        }

        if renderedLooksUnresolved(rendered, keyPrefix: keyPrefix) {
            return "\(count) \(category.localizedName)"
        }
        return rendered
    }

    private static func renderedLooksUnresolved(_ rendered: String, keyPrefix: String) -> Bool {
        rendered == keyPrefix || rendered.hasPrefix("\(keyPrefix) ")
    }

    /// English-style join: "a, b and c". Localization of the
    /// conjunction is folded into the suffix string so we don't have
    /// to chase the Oxford-comma debate per language.
    private static func joinWithAnd(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        case 2:
            return "\(parts[0]) "
                + String(
                    localized: "privacy.error.scrubLeaked.conjunction",
                    bundle: .module
                ) + " \(parts[1])"
        default:
            let head = parts.dropLast().joined(separator: ", ")
            let tail = parts.last!
            let conj = String(
                localized: "privacy.error.scrubLeaked.conjunction",
                bundle: .module
            )
            return "\(head) \(conj) \(tail)"
        }
    }
}

/// How fresh detections on an outbound request are confirmed.
enum PrivacyReviewMode: Sendable, Equatable {
    /// Normal behaviour: chat UI requests open the review sheet, other
    /// origins follow `requireReviewForNonInteractive`.
    case interactive
    /// Model steps inside a delegated loop the user is not looking at
    /// (Computer Use). Every fresh detection is redacted
    /// without a sheet: a sheet opened in the chat window while the
    /// agent drives another app goes unanswered, the loop's per-step
    /// timeout cancels it, and the run fails. Scrubbing everything keeps
    /// screen text out of the cloud unredacted.
    case autoScrub
}

/// What the owner picked for the Privacy Filter as their phone's voice call
/// started (docs/MOBILE_PROTOCOL.md §6.5): a review read out mid-call is
/// slow to answer, so the call can do without one.
enum VoiceCallPrivacy: String, Sendable {
    /// The call's turns go out as written.
    case off
    /// Every detection is redacted, with no review.
    case auto
}

enum PrivacyFilterPipeline {
    /// What `applyOutboundDetailed` hands back to the request layer.
    struct OutboundResult: Sendable {
        /// The messages to send (scrubbed when the filter ran).
        let messages: [ChatMessage]
        /// The scope's redaction map, for unscrubbing the reply. Kept
        /// even when this send went out as written (conversation policy
        /// `off`), so placeholders the provider still remembers from an
        /// earlier turn resolve.
        let map: RedactionMap?
        /// Whether the filter scanned and scrubbed this send.
        let filterApplied: Bool
    }

    /// Tuple form of `applyOutboundDetailed`, kept for callers that only
    /// need the messages and map.
    static func applyOutbound(
        messages: [ChatMessage],
        sessionId: String?,
        providerId: UUID,
        requestSource: RequestSource = .httpAPI,
        reviewMode: PrivacyReviewMode = .interactive
    ) async throws -> (messages: [ChatMessage], map: RedactionMap?) {
        let result = try await applyOutboundDetailed(
            messages: messages,
            sessionId: sessionId,
            providerId: providerId,
            requestSource: requestSource,
            reviewMode: reviewMode
        )
        return (result.messages, result.map)
    }

    /// Outbound scrub. Returns the original messages + `nil` map when
    /// the filter is disabled, when the model isn't loaded, or when a
    /// detection error fires; otherwise returns the substituted
    /// messages plus the map (so streaming + parse-response paths can
    /// unscrub the replies).
    ///
    /// Throws `PrivacyFilterPipelineError.reviewCanceled` when the
    /// user dismisses the redaction review sheet. Callers must catch
    /// this and abort the send.
    ///
    /// `requestSource` gates interactive review by origin: only
    /// `.chatUI` requests may suspend on the review sheet. HTTP API,
    /// plugin, and P2P requests never present UI — with fresh
    /// detections they either fail closed
    /// (`.reviewRequiresInteractive`, the default) or auto-approve
    /// (when the user disabled `requireReviewForNonInteractive`).
    /// The default `.httpAPI` is the conservative, never-interactive
    /// choice for callers that don't thread a source explicitly.
    ///
    /// State is keyed by the privacy scope: `ChatExecutionContext.privacyScopeId`
    /// (the root chat, shared with its subagents) when bound, else
    /// `sessionId`.
    static func applyOutboundDetailed(
        messages: [ChatMessage],
        sessionId: String?,
        providerId: UUID,
        requestSource: RequestSource = .httpAPI,
        reviewMode: PrivacyReviewMode = .interactive,
        confidential: Bool = false
    ) async throws -> OutboundResult {
        let config = PrivacyFilterStore.snapshot()
        guard config.isEnabled(forProviderId: providerId) else {
            // Distinguish master-off vs per-provider-off so users can
            // tell which switch needs flipping from the log alone.
            // Use `print` (not debugLog) so the line surfaces in the
            // same stdout stream as the rest of the chat pipeline —
            // debugLog goes to /tmp/osaurus_debug.log which is easy to
            // miss when chasing a "filter isn't running" report.
            let providerOverride = config.providerOverrides[providerId.uuidString]
            print(
                "[PrivacyFilter] Bypass: filter disabled. master=\(config.enabled) provider=\(providerId.uuidString) providerOverride=\(providerOverride.map(String.init(describing:)) ?? "nil")"
            )
            return OutboundResult(messages: messages, map: nil, filterApplied: false)
        }
        // The owner turned the filter off for their phone call.
        if ChatExecutionContext.voiceCallPrivacy == .off {
            print("[PrivacyFilter] Bypass: turned off for this voice call by the owner.")
            Logger(subsystem: "ai.osaurus", category: "privacy.filter").notice(
                "Privacy Filter bypassed: turned off for this voice call"
            )
            return OutboundResult(messages: messages, map: nil, filterApplied: false)
        }
        let scopeId = ChatExecutionContext.privacyScopeId ?? sessionId ?? Self.fallbackSessionId(for: messages)
        let store = SessionRedactionStore.shared
        // The user turned the filter off for this conversation. Checked
        // before the model loads; re-checked under the review lock in
        // case a pending review just switched it.
        if await store.effectivePolicy(scopeId, config: config) == .off {
            print("[PrivacyFilter] Bypass: turned off for this conversation (scope \(scopeId)).")
            return OutboundResult(messages: messages, map: await store.get(scopeId), filterApplied: false)
        }
        if ChatExecutionContext.voiceCallPrivacy == .auto {
            Logger(subsystem: "ai.osaurus", category: "privacy.filter").notice(
                "Privacy Filter review set to auto-accept for this voice call"
            )
        }
        // `confidential`: this exact payload goes end-to-end encrypted to an
        // attested enclave. A plaintext fallback re-runs with it false.
        let confidentialPolicy = confidential ? config.confidentialModelPolicy : nil
        if confidential, config.passesEncryptedTurnsUnfiltered {
            print("[PrivacyFilter] Bypass: end-to-end encrypted turn (confidential policy off).")
            return OutboundResult(messages: messages, map: await store.get(scopeId), filterApplied: false)
        }
        let relaxed = confidentialPolicy == .relaxed
        // Every detection redacted, unasked, when the call chose so or the
        // turn is relaxed (what is left to redact is never asked about).
        let reviewMode =
            ChatExecutionContext.voiceCallPrivacy == .auto || relaxed ? .autoScrub : reviewMode
        // Decouple the on-device AI model from the deterministic regex
        // layer. When the user has AI detection OFF we never load the
        // bundle and never fail-closed on a missing model — the regex
        // layer (built-ins / presets / custom rules) runs standalone,
        // so the filter is fully usable without the ~2.8 GB download.
        let useModel = config.aiDetectionEnabled
        // Run whichever backend is actually on disk: the user's default
        // if installed, else the other one. Only fail-closed when
        // nothing is installed at all.
        let backend = config.resolvedAIBackend(isInstalled: PrivacyAIBackend.isBundleInstalled)
            ?? config.aiDetectionBackend
        if useModel {
            // Warm the resolved backend, bounded to a single lazy-load
            // attempt per call so a corrupt bundle can't trap every
            // outbound request in a load loop.
            var ready = false
            var loadError: String?
            switch backend {
            case .openai:
                // PrivacyFilterEngine is @MainActor; the await hops to main
                // for one property read + one detect() per outbound call.
                var isLoaded = await PrivacyFilterEngine.shared.isLoaded
                if !isLoaded {
                    let bundleDir = PrivacyFilterModelBundle.directoryURL()
                    if PrivacyFilterModelBundle.exists(at: bundleDir) {
                        do {
                            try await PrivacyFilterEngine.shared.loadIfNeeded(bundle: bundleDir)
                            isLoaded = await PrivacyFilterEngine.shared.isLoaded
                        } catch {
                            loadError = error.localizedDescription
                        }
                    } else {
                        loadError = "no privacy model installed (looked for OpenAI Privacy Filter at \(bundleDir.path) and Rampart)"
                    }
                }
                ready = isLoaded
            case .rampart:
                if RampartModelManager.bundleExists() {
                    do {
                        if LocalRuntimeBackendStore.shared.resolvedEngine(
                            for: .privacyNER,
                            modelId: RampartModelManager.repoId,
                            modelName: PrivacyAIBackend.rampart.rawValue
                        ) == .trex,
                            let trex = LocalRuntimeBackends.trexPrivacyNER
                        {
                            try await trex.loadIfNeeded(
                                kind: .rampart,
                                directory: RampartModelManager.directoryURL()
                            )
                        } else {
                            try await RampartModelManager.shared.loadIfNeeded()
                        }
                        ready = true
                    } catch {
                        loadError = error.localizedDescription
                    }
                } else {
                    loadError = "no privacy model installed (looked for Rampart, AIguard Chinese PII, and OpenAI Privacy Filter)"
                }
            case .aiguard:
                if AIguardModelManager.bundleExists() {
                    do {
                        if LocalRuntimeBackendStore.shared.resolvedEngine(
                            for: .privacyNER,
                            modelId: AIguardModelManager.repoId,
                            modelName: PrivacyAIBackend.aiguard.rawValue
                        ) == .trex,
                            let trex = LocalRuntimeBackends.trexPrivacyNER
                        {
                            try await trex.loadIfNeeded(
                                kind: .aiguard,
                                directory: AIguardModelManager.directoryURL()
                            )
                        } else {
                            try await AIguardModelManager.shared.loadIfNeeded()
                        }
                        ready = true
                    } catch {
                        loadError = error.localizedDescription
                    }
                } else {
                    loadError = "no privacy model installed (looked for AIguard Chinese PII, Rampart, and OpenAI Privacy Filter)"
                }
            }
            // Fail-CLOSED: the user enabled AI detection expecting their
            // PII to be scrubbed before reaching cloud providers. If we
            // can't actually run the model, blocking the send (with an
            // explanation) is the safer default than silently sending
            // raw text.
            guard ready else {
                let detail = loadError ?? "engine not loaded"
                print("[PrivacyFilter] BLOCKING send: \(detail).")
                throw PrivacyFilterPipelineError.engineUnavailable(detail)
            }
            let fallbackNote =
                backend == config.aiDetectionBackend
                ? "" : "; default [\(config.aiDetectionBackend.rawValue)] not installed, using installed model"
            print(
                "[PrivacyFilter] Outbound: filter ENABLED (AI [\(backend.rawValue)] + regex) for provider \(providerId.uuidString)\(fallbackNote); running detection."
            )
        } else {
            print(
                "[PrivacyFilter] Outbound: filter ENABLED (regex-only, AI detection off) for provider \(providerId.uuidString); running detection."
            )
        }

        // Build the effective regex rule set ONCE per pipeline call.
        // This snapshot drives both the detection pass below and the
        // post-scrub invariant — using the same ruleset on both ends
        // means a user toggling off, say, the phone built-in turns off
        // its detection AND its leak check symmetrically (consistent
        // with the documented behaviour in settings).
        let ruleset = RegexEntityDetector.EffectiveRuleSet.build(from: config)

        // One detect → review pass per scope at a time: parallel
        // subagents finding the same value open one sheet, and the
        // waiting pass sees the first one's decisions as carry-over.
        await store.acquireReviewLock(scopeId)
        do {
            try Task.checkCancellation()
            let result = try await detectReviewAndScrub(
                messages: messages,
                scopeId: scopeId,
                sessionId: sessionId,
                providerId: providerId,
                config: config,
                ruleset: ruleset,
                useModel: useModel,
                backend: backend,
                requestSource: requestSource,
                reviewMode: reviewMode,
                relaxed: relaxed
            )
            await store.releaseReviewLock(scopeId)
            return result
        } catch {
            await store.releaseReviewLock(scopeId)
            throw error
        }
    }

    /// Whether a fresh detection goes to the review sheet, or is
    /// redacted without asking. Order: delegated-loop auto-scrub, the
    /// conversation's policy, a conversation-wide "always redact" for
    /// the category, then the setting for where the text came from.
    static func needsReview(
        _ entity: DetectedEntity,
        policy: ConversationPrivacyPolicy,
        config: PrivacyFilterConfiguration,
        categoryDecisions: [EntityCategory: PrivacyCategoryDecision],
        reviewMode: PrivacyReviewMode
    ) -> Bool {
        if reviewMode == .autoScrub { return false }
        if policy != .ask { return false }
        if categoryDecisions[entity.category] == .alwaysRedact { return false }
        switch entity.origin {
        case .userInput: return true
        case .toolResult: return config.toolResultPolicy == .ask
        case .modelOutput: return config.modelOutputPolicy == .ask
        }
    }

    /// Values the user's own presets and custom rules match anywhere in
    /// `messages`. A relaxed encrypted turn still redacts these.
    static func userRuleOriginals(
        in messages: [ChatMessage],
        ruleset: RegexEntityDetector.EffectiveRuleSet
    ) -> Set<String> {
        let userRules = RegexEntityDetector.EffectiveRuleSet(
            builtins: [], presets: ruleset.presets, customs: ruleset.customs)
        guard !userRules.isEmpty else { return [] }
        var originals = Set<String>()
        for segment in messages.originSegments() {
            for match in RegexEntityDetector.detect(in: segment.text, ruleset: userRules, includingNested: true) {
                originals.insert(match.original)
            }
        }
        return originals
    }

    /// Ids in `messages` that name this Desktop's own workflow runs and drafts, uppercased: Osaurus writes them
    /// (the Architect's note of a test run from the panel or the iPhone, "run 5388595A-…"), and the classifier read
    /// them as secrets. Only an id a record here has: a key that merely looks like one is still caught.
    static func appRecordIds(in messages: [ChatMessage]) async -> Set<String> {
        let uuid = #/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/#
        let candidates = Set(
            messages.scrubbableTexts().flatMap { text in
                text.matches(of: uuid).compactMap { UUID(uuidString: String($0.output)) }
            })
        guard !candidates.isEmpty else { return [] }
        // From memory only (the drafts, their tests, the runs going now): never a database read on the main actor.
        let known = await MainActor.run {
            let drafts = WorkflowDraftStore.shared.drafts
            var ids = Set(drafts.keys).union(WorkflowRunStore.shared.live.keys)
            for draft in drafts.values { ids.formUnion(draft.testRunIDs) }
            return candidates.intersection(ids)
        }
        return Set(known.map(\.uuidString))
    }

    /// The step ids (`fetch`, `rewrite`) of the draft this chat builds, the first of `sessionIds` that has one:
    /// Osaurus's own names for its steps, in the draft's test results and the model's edits. The classifier read the
    /// word `fetch` as a person and held the Architect's test for review. Blanked in tool arguments and results only
    /// (`ChatMessage.blankingStepIds`), never exempted: the same word the person typed is still found. Another
    /// draft's steps are nothing to this chat. From memory only: never a database read on main.
    static func draftStepIds(sessionIds: [String?]) async -> Set<String> {
        await MainActor.run {
            let store = WorkflowDraftStore.shared
            guard let draft = sessionIds.lazy.compactMap({ store.draft(forSession: $0) }).first else { return [] }
            return Set(draft.definition.nodes.map(\.id).filter { !$0.isEmpty })
        }
    }

    private static func detectReviewAndScrub(
        messages: [ChatMessage],
        scopeId: String,
        sessionId: String?,
        providerId: UUID,
        config: PrivacyFilterConfiguration,
        ruleset: RegexEntityDetector.EffectiveRuleSet,
        useModel: Bool,
        backend: PrivacyAIBackend,
        requestSource: RequestSource,
        reviewMode: PrivacyReviewMode,
        relaxed: Bool = false
    ) async throws -> OutboundResult {
        let store = SessionRedactionStore.shared
        let sid = scopeId
        let map = await store.getOrCreate(sid, conversationID: UUID())
        let policy = await store.effectivePolicy(sid, config: config)
        if policy == .off {
            print("[PrivacyFilter] Bypass: turned off for this conversation (scope \(sid)).")
            return OutboundResult(messages: messages, map: map, filterApplied: false)
        }
        let categoryDecisions = await store.categoryDecisions(sid)
        // Never Redact list + conversation-wide "never redact this
        // category": dropped before review, exempt from the leak scan.
        let userRuleOriginals = relaxed ? Self.userRuleOriginals(in: messages, ruleset: ruleset) : []
        let appIds = await Self.appRecordIds(in: messages)
        let stepIds = await Self.draftStepIds(
            sessionIds: [ChatExecutionContext.currentSessionId, sessionId, scopeId])
        let isExempt: @Sendable (String, EntityCategory) -> Bool = { original, category in
            categoryDecisions[category] == .neverRedact || config.isNeverRedacted(original)
                || appIds.contains(original.uppercased())
                || (relaxed && PrivacyFilterConfiguration.confidentialRelaxedCategories.contains(category)
                    && !userRuleOriginals.contains(original))
        }

        // Per-message detection scope: the latest user turn (plus any
        // messages following it), and earlier segments this map has not
        // scanned yet. Earlier turns normally passed through detect →
        // review on a prior call, and their originals live in the map;
        // re-classifying the entire history on every send was the
        // dominant latency cost — at 20 turns it ran the MoE 20× per
        // request for zero new information. But a reopened chat, or one
        // whose map was forgotten or evicted, carries history the map
        // never saw, and the `applyingScrub` pass below can only
        // substitute originals the map knows.
        let turnStart = messages.latestUserTurnStart
        let allSegments = messages.originSegments(stepIds: stepIds)
        let allDigests = allSegments.map { RedactionMap.segmentDigest($0.text) }
        let alreadyScanned = await map.scanned(among: allDigests)
        var segments: [(text: String, origin: PrivacySegmentOrigin)] = []
        var scannedDigests: [Data] = []
        var detectionIndices = Set<Int>()
        for (segment, digest) in zip(allSegments, allDigests)
        where segment.index >= turnStart || !alreadyScanned.contains(digest) {
            segments.append((text: segment.text, origin: segment.origin))
            scannedDigests.append(digest)
            detectionIndices.insert(segment.index)
        }
        if segments.isEmpty {
            return OutboundResult(messages: messages, map: map, filterApplied: true)
        }

        // Snapshot the map BEFORE detection. The originals set
        // partitions new (needs review) from previously-approved
        // (auto-approved against this turn's text). The counters
        // snapshot lets the cancel branch below rewind indices so a
        // retry on the same originals reuses the same placeholders
        // the user just saw — counters stay monotonic across
        // APPROVED sends, only canceled detections rewind.
        let preExistingSnapshot = await map.snapshot()
        let preExistingOriginals: Set<String> = Set(preExistingSnapshot.map(\.1))
        let preDetectionCounters = await map.counterSnapshot
        let sessionSkipped = await map.skippedOriginals

        var detections: [DetectedEntity] = []
        for (segment, origin) in segments {
            if segment.isEmpty { continue }
            do {
                let segmentDetections = try await PrivacyFilterEngine.shared.detect(
                    in: segment,
                    map: map,
                    skipCodeBlocks: config.skipCodeBlocks,
                    ruleset: ruleset,
                    useModel: useModel,
                    backend: backend,
                    includingNested: true
                )
                // Stamp the source segment onto every detection
                // before append so the review sheet can render the
                // surrounding text. Engine returns the entity with
                // `containingText == nil`; this rewrap is cheap
                // (struct copy with one string ref) and keeps the
                // engine API segment-agnostic.
                let stamped = segmentDetections.map { $0.withContainingText(segment, origin: origin) }
                detections.append(contentsOf: stamped)
            } catch {
                // Fail-CLOSED on detection failure too — the user
                // enabled the filter expecting protection; a model
                // crash mid-detection isn't a license to send raw PII.
                let detail = error.localizedDescription
                print("[PrivacyFilter] BLOCKING send: detection threw on segment (\(detail)).")
                throw PrivacyFilterPipelineError.engineUnavailable("detection failed: \(detail)")
            }
        }

        // Deduplicate by original string so the review sheet doesn't
        // show "Alice" twice when the user mentions it across two
        // messages — the placeholder is already idempotent in the map.
        // When one original appears in several places, the row keeps the
        // origin most worth asking about (what the user typed, then a
        // tool result, then the model's own text).
        func originRank(_ origin: PrivacySegmentOrigin) -> Int {
            switch origin {
            case .userInput: return 0
            case .toolResult: return 1
            case .modelOutput: return 2
            }
        }
        var firstIndex: [String: Int] = [:]
        var deduped: [DetectedEntity] = []
        for entity in detections {
            if let idx = firstIndex[entity.original] {
                if originRank(entity.origin) < originRank(deduped[idx].origin) {
                    deduped[idx] = entity
                }
            } else {
                firstIndex[entity.original] = deduped.count
                deduped.append(entity)
            }
        }
        detections = deduped

        // Exempt originals (Never Redact list, "never redact this
        // category here") skip review and substitution. Un-intern the
        // fresh ones; an exempt original interned on an earlier turn
        // keeps its placeholder so replies still resolve it.
        let exemptFresh = Set(
            detections
                .filter { isExempt($0.original, $0.category) && !preExistingOriginals.contains($0.original) }
                .map(\.original)
        )
        if !exemptFresh.isEmpty {
            await map.removeOriginals(exemptFresh)
        }
        detections.removeAll { isExempt($0.original, $0.category) }

        // Originals the user already skipped this session stay skipped:
        // no second review prompt and no substitution. Detection re-
        // interned them, so un-intern here too (counters untouched; a
        // gap in indices is harmless, reusing a shipped one is not).
        if !sessionSkipped.isEmpty {
            let reSkipped = Set(detections.map(\.original)).intersection(sessionSkipped)
            if !reSkipped.isEmpty {
                await map.removeOriginals(reSkipped)
                detections.removeAll { reSkipped.contains($0.original) }
            }
        }

        // Partition: originals already minted on a prior turn (the
        // user reviewed them then) are silently re-approved this
        // turn. Only fresh originals reach the review sheet.
        var newDetections: [DetectedEntity] = []
        var carryOverCount = 0
        for entity in detections {
            if preExistingOriginals.contains(entity.original) {
                carryOverCount += 1
            } else {
                newDetections.append(entity)
            }
        }

        // Log per-category counts — never the original strings. The
        // whole point of the filter is to keep PII out of cloud logs,
        // and our own stdout is the easiest spot to forget about.
        let categoryCounts = Dictionary(grouping: newDetections, by: \.category)
            .mapValues(\.count)
            .map { "\($0.key.rawValue):\($0.value)" }
            .sorted()
            .joined(separator: ", ")
        print(
            "[PrivacyFilter] Detection complete: \(newDetections.count) new entities (+\(carryOverCount) carried over) across \(segments.count) segments [\(categoryCounts)]"
        )

        // Materialise carry-over entries as auto-approved entities so
        // they get substituted by `applyingScrub` regardless of which
        // message in the history they appear in.
        let carryOverApproved: [DetectedEntity] = preExistingSnapshot.compactMap { (placeholder, original) in
            if isExempt(original, placeholder.category) { return nil }
            return DetectedEntity(
                category: placeholder.category,
                original: original,
                range: original.startIndex ..< original.startIndex,
                placeholder: placeholder,
                approved: true,
                containingText: nil
            )
        }

        // Carry-over substitutions can also change a skipped URL. Run
        // them through the same final gate as newly reviewed values.
        if newDetections.isEmpty && carryOverApproved.isEmpty {
            await map.markScanned(scannedDigests)
            return OutboundResult(messages: messages, map: map, filterApplied: true)
        }

        // Route each fresh detection: redacted without asking (the
        // conversation's policy, a category answer, or the tool-result /
        // model-output settings), or into the review sheet.
        var toReview: [DetectedEntity] = []
        var autoApproved: [DetectedEntity] = []
        for entity in newDetections {
            if Self.needsReview(
                entity,
                policy: policy,
                config: config,
                categoryDecisions: categoryDecisions,
                reviewMode: reviewMode
            ) {
                toReview.append(entity)
            } else {
                var approvedEntity = entity
                approvedEntity.approved = true
                autoApproved.append(approvedEntity)
            }
        }
        if !autoApproved.isEmpty {
            print(
                "[PrivacyFilter] Review: redacting \(autoApproved.count) detection(s) without asking (policy=\(policy.rawValue), mode=\(reviewMode)); \(toReview.count) to review."
            )
        }

        // Hand only the detections that need asking to the review
        // service. Interactive (chat UI) requests suspend on the sheet
        // until the user confirms; non-interactive origins (HTTP API,
        // plugin, P2P) never present UI — even when a chat window has
        // a presenter registered — so a server-origin request can't
        // hang its client on a sheet the user isn't expecting. They
        // fail closed (or auto-approve per the settings opt-out).
        let outcome: PrivacyReviewOutcome
        if toReview.isEmpty {
            outcome = .approved([])
        } else {
            outcome = await PrivacyReviewService.shared.review(
                detections: toReview,
                sessionId: sid,
                // A sub-agent of a phone run is built as a chat-UI engine
                // (`AgentSubagentRunner`), but the person is on the phone, not
                // at this Mac: its review goes where the parent's would.
                allowInteractive: requestSource == .chatUI && !ChatExecutionContext.reviewsElsewhere,
                // A non-interactive caller normally fails closed; the owner's
                // paired phone, or the device a hosted run is for, can answer
                // instead of blocking the send.
                allowRemote: ChatExecutionContext.reviewsElsewhere,
                providerId: providerId
            )
        }
        let approvedFromReview: [DetectedEntity]
        switch outcome {
        case .approved(let entities):
            approvedFromReview = entities + autoApproved
        case .blockedNonInteractive:
            // Fail-closed block for a non-UI caller. Same map rollback
            // as the cancel branch (the interned detections never
            // shipped), but a distinct typed error so the HTTP client
            // gets an actionable 422 instead of an ambiguous cancel.
            let freshOriginals = Set(newDetections.map(\.original))
            await map.rollbackToSnapshot(
                removingOriginals: freshOriginals,
                counters: preDetectionCounters
            )
            throw PrivacyFilterPipelineError.reviewRequiresInteractive(
                detectionCount: toReview.count
            )
        case .canceled:
            // User cancelled the send (Cancel button, sheet
            // dismissed, or the awaiting Task was cancelled by the
            // Stop button). `RemoteProviderService` aborts without
            // firing HTTP; the chat layer maps this back to a UI
            // cancel (remove turns, restore draft) — see
            // `ChatView.send` cancel handling.
            //
            // Before throwing, undo the side effects of detection.
            // It already interned every `newDetections` original
            // into the per-session map; without rollback the next
            // send sees them in the carry-over set and skips the
            // dialog entirely. Counter rewind is safe — the
            // placeholders never left this map.
            let freshOriginals = Set(newDetections.map(\.original))
            await map.rollbackToSnapshot(
                removingOriginals: freshOriginals,
                counters: preDetectionCounters
            )
            throw PrivacyFilterPipelineError.reviewCanceled
        }

        // Final substitution list = this turn's approved entities
        // PLUS every previously-approved (carry-over) entity. Prior
        // approvals always count: the user already reviewed them once,
        // so we don't ask again on every send, and we DON'T let a
        // user un-tick this turn cause those values to ship raw.
        let approved = approvedFromReview + carryOverApproved
        let approvedCount = approved.filter { $0.approved }.count
        let skippedCount = approvedFromReview.count - approvedFromReview.filter { $0.approved }.count
        print("[PrivacyFilter] Review outcome: \(approvedCount) approved, \(skippedCount) skipped")

        let substitutions = ScrubSubstitutions(approved: approved)
        let scrubbed = try scrubOutboundMessages(messages, substitutions: substitutions)

        // Substitution sanity check. If the user approved entities but
        // not a single message field actually changed, something is
        // wrong with the scrub wiring (entity.original not matching
        // the wire text, codepoint normalization mismatch, etc.). Fail-
        // CLOSED rather than ship the original raw text and pretend
        // we redacted. The thrown error surfaces to the chat layer
        // as a non-generic message the user can act on.
        let diff = diffMessages(before: messages, after: scrubbed)
        if approvedCount > 0 {
            print(
                "[PrivacyFilter] Scrub applied: approved=\(approvedCount) changedFields=\(diff.changedCount)/\(messages.count)"
            )
            if diff.changedCount == 0 && !newDetections.isEmpty {
                print(
                    "[PrivacyFilter] SCRUB NO-OP detected: \(approvedCount) approved entities produced zero substitutions. Blocking send."
                )
                throw PrivacyFilterPipelineError.scrubNoOp(approvedCount: approvedCount)
            }
        }

        // Post-scrub invariant. The classifier + review path is
        // probabilistic — the model can miss PII, the user can
        // mistakenly untick a row, substitution can fail on weird
        // unicode. The regex layer is deterministic, so we use it as
        // a final gate: re-scan every scrubbable field on the
        // SCRUBBED messages with the SAME ruleset, and if any built-
        // in / preset / custom rule still matches, block the send.
        //
        // We intentionally re-run against `scrubbed`, not `messages`,
        // so we see what would actually go out on the wire (post
        // placeholder substitution). The matched values are NEVER
        // logged or echoed — only category counts surface to the
        // user, and even those go through localized plural strings.
        //
        // Originals the user EXPLICITLY skipped in the review sheet
        // are excluded from the leak count — they tripped the regex
        // by definition (they were in the detection list), and
        // counting them again would block the send right after the
        // user told us to let them through.
        let skippedThisTurn: Set<String> = Set(
            approvedFromReview
                .filter { !$0.approved }
                .map(\.original)
        )
        // Make the skip final for the rest of the session (see
        // `RedactionMap.markSkipped`). Earlier skips are exempt from
        // the leak scan too, or a skipped phone number would block
        // the next agent-loop iteration as a "leak".
        await map.markSkipped(skippedThisTurn)
        let skippedOriginals = skippedThisTurn.union(sessionSkipped)
        // A skipped URL containing an approved value now has a different
        // spelling. Compare only the exact URL with those substitutions,
        // never its prefix, domain or contents. Nested matches still face
        // their own independent checks (including in a skipped URL).
        var projectedURLs = Set<String>()
        for entity in deduped where entity.category == .url {
            let url = entity.original
            guard skippedOriginals.contains(url) || isExempt(url, .url) else { continue }
            let projected = substitutions.applying(to: url)
            if projected != url { projectedURLs.insert(projected) }
        }
        // Scope the regex re-scan to the messages detection actually
        // classified this pass. Carry-over substitution can dirty
        // EARLIER history messages (a prior-turn placeholder re-applied
        // to an old assistant reply); those messages were not in
        // detection scope, so regex hits there (e.g. URLs the model
        // itself emitted last turn) were never reviewable and must not
        // block the send. Substitution failures in those messages are
        // still caught by the per-original assertion below, which
        // checks every approved original against the FULL scrubbed
        // history.
        let scopedDirtyIndices = diff.dirtyIndices.filter { detectionIndices.contains($0) }
        let leaks = Self.scanForLeaks(
            in: scrubbed,
            ruleset: ruleset,
            ignoreOriginals: skippedOriginals,
            dirtyIndices: scopedDirtyIndices,
            skipCodeBlocks: config.skipCodeBlocks,
            exempt: { original, category in
                isExempt(original, category) || (category == .url && projectedURLs.contains(original))
            },
            stepIds: stepIds
        )

        // Per-original assertion: every APPROVED entity should be
        // absent from the scrubbed wire payload. Regex-backed
        // categories are covered by the `leaks` scan above, but
        // model-only categories (person, address, date, secret)
        // never reach the regex detector — a substitution mismatch
        // (case folding, unicode normalisation, partial overlap
        // with a longer match) would silently send the raw original.
        // We catch that here and report it as a leak in the entity's
        // category so the chat layer surfaces the same blocking
        // error users see for regex leaks.
        let approvedOriginals: [DetectedEntity] = approved.filter { $0.approved }
        if !approvedOriginals.isEmpty {
            var mlLeaks: [EntityCategory: Int] = [:]
            let scrubbedTexts = scrubbed.scrubbableTexts()
            for entity in approvedOriginals {
                let needle = entity.original
                if needle.isEmpty { continue }
                for text in scrubbedTexts where text.contains(needle) {
                    mlLeaks[entity.category, default: 0] += 1
                    break
                }
            }
            if !mlLeaks.isEmpty {
                let summary =
                    mlLeaks
                    .map { "\($0.key.rawValue):\($0.value)" }
                    .sorted()
                    .joined(separator: ", ")
                print(
                    "[PrivacyFilter] APPROVED ORIGINAL FOUND IN SCRUBBED PAYLOAD — substitution failed, blocking send. counts=[\(summary)]"
                )
                throw PrivacyFilterPipelineError.scrubLeaked(categoryCounts: mlLeaks)
            }
        }
        if !leaks.isEmpty {
            let summary =
                leaks
                .map { "\($0.key.rawValue):\($0.value)" }
                .sorted()
                .joined(separator: ", ")
            print("[PrivacyFilter] POST-SCRUB INVARIANT TRIPPED — blocking send. counts=[\(summary)]")
            throw PrivacyFilterPipelineError.scrubLeaked(categoryCounts: leaks)
        }
        await map.markScanned(scannedDigests)

        // Tell the chat layer which (original, placeholder) pairs
        // shipped on this turn so it can fold them into its session-
        // scoped highlight dict. The chat UI then renders matching
        // spans with an inline accent underline + hover popover. We
        // only post when at least one entity made it past the user's
        // review — purely-skipped turns have nothing to highlight.
        // Posted AFTER the post-scrub invariant so a blocked send
        // never decorates a bubble whose text actually leaked.
        //
        // Payload is in-process only; we never serialize it to disk
        // or include it in remote requests. The originals are PII —
        // by the time they reach the chat-window observer they're
        // already living in the chat's `ChatTurn.content` anyway, so
        // there's no new exposure surface.
        if approvedCount > 0 && !newDetections.isEmpty {
            let pairs: [[String: String]] = approved.compactMap { entity in
                guard entity.approved, !entity.original.isEmpty else { return nil }
                return [
                    "original": entity.original,
                    "placeholder": entity.placeholder.token,
                ]
            }
            NotificationCenter.default.post(
                name: .privacyFilterRedactionsApproved,
                object: nil,
                userInfo: [
                    "sessionId": sid,
                    "approvedCount": approvedCount,
                    "redactions": pairs,
                ]
            )
        }

        return OutboundResult(messages: scrubbed, map: map, filterApplied: true)
    }

    /// Run the active regex ruleset across every scrubbable field of
    /// `messages` and bucket any matches by category. Empty dict means
    /// "no leaks detected". Callers map this into
    /// `PrivacyFilterPipelineError.scrubLeaked` when non-empty.
    ///
    /// `ignoreOriginals` carries the verbatim strings the user
    /// explicitly skipped in the review sheet — counting them as
    /// leaks would block the send right after the user told us to let
    /// them through. This is the M5 fix; it preserves the safety of
    /// the invariant for *unintended* leaks (the regex caught
    /// something the user never saw) while honouring explicit skips.
    ///
    /// `dirtyIndices` is the H6 optimisation: when non-nil, only
    /// those message indices (i.e. messages whose scrubbable fields
    /// actually changed in this pipeline call) get re-scanned.
    /// Earlier turns either shipped on a prior call (vetted then) or
    /// were untouched by `applyingScrub` (no new text), so re-scanning
    /// them is pure cost. Pass `nil` to scan the whole history (used
    /// by tests and the lower-priority callers).
    ///
    /// `skipCodeBlocks` mirrors the detection pass's code masking.
    /// Detection runs against a `CodeBlockMasker`-masked view (when
    /// the setting is on), so PII inside fenced / inline / indented
    /// code is never detected or reviewable. Re-scanning the RAW text
    /// here would count those spans as "leaks" and block the send on
    /// text the user was never shown — the invariant must see the
    /// same masked view detection saw.
    static func scanForLeaks(
        in messages: [ChatMessage],
        ruleset: RegexEntityDetector.EffectiveRuleSet,
        ignoreOriginals: Set<String> = [],
        dirtyIndices: Set<Int>? = nil,
        skipCodeBlocks: Bool = false,
        exempt: ((String, EntityCategory) -> Bool)? = nil,
        stepIds: Set<String> = []
    ) -> [EntityCategory: Int] {
        var counts: [EntityCategory: Int] = [:]
        // Explicit empty set: nothing changed → nothing to scan.
        if let dirtyIndices, dirtyIndices.isEmpty { return [:] }
        // Read as detection read them: which call each result answers is told from the whole list, which the changed
        // messages can leave the call out of, so a test result is read framed (`unframedTestResult`), not raw.
        for text in messages.scrubbableTexts(only: dirtyIndices, stepIds: stepIds) {
            if text.isEmpty { continue }
            let scanText = skipCodeBlocks ? CodeBlockMasker.mask(text).masked : text
            // Mirror detection's injected-block skip for the same reason
            // as the code masking above.
            let injected = InjectedContextSpans.ranges(in: scanText)
            let matches = RegexEntityDetector.detect(in: scanText, ruleset: ruleset, includingNested: true)
            for match in matches {
                if InjectedContextSpans.overlaps(match.range, injected) { continue }
                if ignoreOriginals.contains(match.original) { continue }
                if exempt?(match.original, match.category) == true { continue }
                counts[match.category, default: 0] += 1
            }
        }
        return counts
    }

    static func scrubOutboundMessages(_ messages: [ChatMessage], approved: [DetectedEntity]) throws -> [ChatMessage] {
        try scrubOutboundMessages(messages, substitutions: ScrubSubstitutions(approved: approved))
    }

    private static func scrubOutboundMessages(
        _ messages: [ChatMessage], substitutions: ScrubSubstitutions
    ) throws -> [ChatMessage] {
        if messages.contains(where: {
            ResponsesItemPayload.signedThinkingWouldChange(
                ($0.responses_output_items ?? []) + ($0.anthropic_thinking_blocks ?? []),
                mapping: substitutions.mapping, order: substitutions.order
            )
        }) { throw PrivacyFilterPipelineError.signedReasoningRedactionUnsupported }
        return messages.applyingScrub(substitutions)
    }

    /// Compare scrubbable fields across two parallel message arrays
    /// and return both the count of changed messages and the indices
    /// (relative to `after`) that changed. Mismatched lengths fall
    /// back to "every index dirty" with a count of `max(before, after)`
    /// so the caller's no-op detection still triggers on the
    /// suspicious case AND the leak scan won't accidentally treat the
    /// shorter array as fully clean.
    static func diffMessages(
        before: [ChatMessage],
        after: [ChatMessage]
    ) -> (changedCount: Int, dirtyIndices: Set<Int>) {
        guard before.count == after.count else {
            let n = max(before.count, after.count)
            return (n, Set(0 ..< n))
        }
        var changedCount = 0
        var dirty: Set<Int> = []
        for (idx, pair) in zip(before, after).enumerated() {
            let (a, b) = pair
            if a.content != b.content {
                changedCount += 1
                dirty.insert(idx)
                continue
            }
            if a.anthropic_thinking_blocks != b.anthropic_thinking_blocks {
                changedCount += 1
                dirty.insert(idx)
                continue
            }
            if a.responses_output_items != b.responses_output_items {
                changedCount += 1
                dirty.insert(idx)
                continue
            }
            if a.reasoning_content != b.reasoning_content {
                changedCount += 1
                dirty.insert(idx)
                continue
            }
            let aArgs = (a.tool_calls ?? []).map(\.function.arguments).joined()
            let bArgs = (b.tool_calls ?? []).map(\.function.arguments).joined()
            if aArgs != bArgs {
                changedCount += 1
                dirty.insert(idx)
                continue
            }
            // Multimodal messages (Computer Use screenshots) carry their
            // text in `contentParts`, which detection scans and
            // `applyingScrub` rewrites. Without this, a redaction found
            // only there reads as "nothing changed" and fails the send
            // as `scrubNoOp`, and the leak scan skips the message.
            if Self.textParts(a) != Self.textParts(b) {
                changedCount += 1
                dirty.insert(idx)
                continue
            }
        }
        return (changedCount, dirty)
    }

    private static func textParts(_ message: ChatMessage) -> [String] {
        (message.contentParts ?? []).compactMap { part in
            if case .text(let text) = part { return text }
            return nil
        }
    }

    /// Wrap a streaming AsyncThrowingStream so each yielded chunk is
    /// passed through a `StreamingUnscrubber` before reaching the
    /// caller. `map == nil` is a pass-through (zero allocation overhead).
    ///
    /// Provider responses interleave three kinds of deltas, all sharing
    /// the U+FFFE in-band sentinel framing defined in `ModelService`:
    ///   • plain content chunks (no sentinel prefix)
    ///   • reasoning deltas prefixed by `\u{FFFE}reasoning:<payload>`
    ///   • bookkeeping sentinels (`\u{FFFE}done:`, `\u{FFFE}stats:`, …)
    ///
    /// A single `StreamingUnscrubber` buffer can't handle all three: a
    /// placeholder split across deltas (`[PHO` then `NE_1]`) only matches
    /// correctly when both fragments belong to the same logical stream.
    /// If we let reasoning + content share a buffer we end up
    /// concatenating their sentinel-prefixed wire forms, which (a)
    /// breaks `[CATEGORY_N]` recognition because U+FFFE+ASCII text gets
    /// wedged between the brackets, and (b) corrupts the sentinel
    /// framing the chat view expects (so reasoning leaks into the
    /// visible message and the Thinking pill gets nothing). The fix is
    /// to maintain a per-rail unscrubber and to leave other sentinels
    /// (stats / done / tool) untouched.
    static func wrapInboundStream(
        _ upstream: AsyncThrowingStream<String, Error>,
        map: RedactionMap?
    ) -> AsyncThrowingStream<String, Error> {
        guard let map else { return upstream }
        return AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                let contentUnscrubber = await StreamingUnscrubber.make(for: map)
                let reasoningUnscrubber = await StreamingUnscrubber.make(for: map)
                let reasoningPrefix = "\u{FFFE}reasoning:"
                let sentinelMarker = "\u{FFFE}"

                do {
                    for try await chunk in upstream {
                        if chunk.hasPrefix(reasoningPrefix) {
                            // Reasoning delta: strip prefix, unscrub
                            // payload through the reasoning-rail
                            // buffer (which can carry tokens across
                            // multiple reasoning deltas), re-encode.
                            let payload = String(chunk.dropFirst(reasoningPrefix.count))
                            let emitted = await reasoningUnscrubber.push(payload)
                            if !emitted.isEmpty {
                                continuation.yield(reasoningPrefix + emitted)
                            }
                        } else if chunk.hasPrefix(sentinelMarker) {
                            // Stats / done / tool sentinel — opaque to
                            // the unscrubber. Pass through verbatim;
                            // it never carries placeholder text.
                            continuation.yield(chunk)
                        } else {
                            let emitted = await contentUnscrubber.push(chunk)
                            if !emitted.isEmpty {
                                continuation.yield(emitted)
                            }
                        }
                    }
                    // Flush both rails. Reasoning gets re-prefixed so
                    // the chat view still routes it to the Thinking
                    // pill.
                    let reasoningTail = await reasoningUnscrubber.flush()
                    if !reasoningTail.isEmpty {
                        continuation.yield(reasoningPrefix + reasoningTail)
                    }
                    let contentTail = await contentUnscrubber.flush()
                    if !contentTail.isEmpty {
                        continuation.yield(contentTail)
                    }
                    continuation.finish()
                } catch {
                    let reasoningTail = await reasoningUnscrubber.flush()
                    if !reasoningTail.isEmpty {
                        continuation.yield(reasoningPrefix + reasoningTail)
                    }
                    let contentTail = await contentUnscrubber.flush()
                    if !contentTail.isEmpty {
                        continuation.yield(contentTail)
                    }
                    // Tool-call errors thrown mid-stream by
                    // `RemoteProviderService._streamRemote` carry the
                    // raw JSON args with `[CATEGORY_N]` placeholders
                    // still embedded — without this pass the local
                    // tool executes with `{"phone":"[PHONE_1]"}`
                    // instead of the real value. Unscrub before the
                    // consumer (Work loop / plugin host) sees them.
                    let unscrubbed = await Self.unscrubToolInvocationError(error, map: map)
                    continuation.finish(throwing: unscrubbed)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    /// Replace placeholder tokens inside a `ServiceToolInvocation` or
    /// `ServiceToolInvocations` thrown mid-stream by the provider.
    /// Other error types pass through unchanged so the unscrubber stays
    /// transparent to the rest of the error taxonomy.
    private static func unscrubToolInvocationError(
        _ error: Error,
        map: RedactionMap
    ) async -> Error {
        if let single = error as? ServiceToolInvocation {
            let scrubbed = await replacePlaceholdersInJSON(single.jsonArguments, map: map)
            return ServiceToolInvocation(
                toolName: single.toolName,
                jsonArguments: scrubbed,
                toolCallId: single.toolCallId,
                geminiThoughtSignature: single.geminiThoughtSignature
            )
        }
        if let batch = error as? ServiceToolInvocations {
            var out: [ServiceToolInvocation] = []
            out.reserveCapacity(batch.invocations.count)
            for inv in batch.invocations {
                let scrubbed = await replacePlaceholdersInJSON(inv.jsonArguments, map: map)
                out.append(
                    ServiceToolInvocation(
                        toolName: inv.toolName,
                        jsonArguments: scrubbed,
                        toolCallId: inv.toolCallId,
                        geminiThoughtSignature: inv.geminiThoughtSignature
                    )
                )
            }
            return ServiceToolInvocations(invocations: out)
        }
        return error
    }

    /// One-shot unscrub for non-streaming responses and tool-call
    /// argument JSON. Mirrors the streaming path's tokenizer.
    static func unscrubInbound(
        content: String?,
        toolCalls: [ToolCall]?,
        map: RedactionMap?
    ) async -> (content: String?, toolCalls: [ToolCall]?) {
        guard let map else { return (content, toolCalls) }
        var resolvedContent = content
        if let raw = content {
            resolvedContent = await replacePlaceholders(in: raw, map: map)
        }
        var resolvedCalls = toolCalls
        if let calls = toolCalls {
            var out: [ToolCall] = []
            out.reserveCapacity(calls.count)
            for call in calls {
                let scrubbed = await replacePlaceholdersInJSON(
                    call.function.arguments,
                    map: map
                )
                out.append(
                    ToolCall(
                        id: call.id,
                        type: call.type,
                        function: ToolCallFunction(name: call.function.name, arguments: scrubbed),
                        geminiThoughtSignature: call.geminiThoughtSignature
                    )
                )
            }
            resolvedCalls = out
        }
        return (resolvedContent, resolvedCalls)
    }

    /// Restore a complete provider-native Item/event through the same payload
    /// view used for outbound scanning. Identity, opaque reasoning and media
    /// bytes remain untouched. Delta fragments need a per-item streaming
    /// unscrubber before this full-object helper, not stateless replacement.
    static func unscrubInboundJSON(_ value: JSONValue, map: RedactionMap?) async -> JSONValue {
        guard let map else { return value }
        let entries = await map.snapshot()
        let mapping = Dictionary(uniqueKeysWithValues: entries.map { ($0.0.token, $0.1) })
        guard !mapping.isEmpty else { return value }
        let order = mapping.keys.sorted { $0.count > $1.count }
        return ResponsesItemPayload.applyingScrub([value], mapping: mapping, order: order)[0]
    }

    // MARK: - One-shot placeholder replacement

    /// Sweep `text` for `[CATEGORY_N]` tokens and replace each known
    /// one with its mapped original. Unknown tokens are left in place
    /// + logged once.
    private static func replacePlaceholders(in text: String, map: RedactionMap) async -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard let openIdx = text.range(of: "[", range: cursor ..< text.endIndex) else {
                out.append(contentsOf: text[cursor...])
                break
            }
            out.append(contentsOf: text[cursor ..< openIdx.lowerBound])
            guard let closeIdx = text.range(of: "]", range: openIdx.upperBound ..< text.endIndex) else {
                out.append(contentsOf: text[openIdx.lowerBound...])
                break
            }
            let tokenRange = openIdx.lowerBound ..< closeIdx.upperBound
            let token = String(text[tokenRange])
            if let original = await map.resolve(token: token) {
                out.append(original)
            } else {
                out.append(token)
                if looksLikePlaceholder(token) {
                    debugLog("[PrivacyFilter] Unknown placeholder in response: \(token)")
                }
            }
            cursor = tokenRange.upperBound
        }
        return out
    }

    private static func replacePlaceholdersInJSON(_ raw: String, map: RedactionMap) async -> String {
        guard let data = raw.data(using: .utf8),
            let value = try? JSONSerialization.jsonObject(
                with: data,
                options: [.fragmentsAllowed]
            )
        else {
            return await replacePlaceholders(in: raw, map: map)
        }
        let scrubbed = await scrubJSON(value, map: map)
        guard
            let outData = try? JSONSerialization.data(
                withJSONObject: scrubbed,
                options: [.fragmentsAllowed, .sortedKeys]
            )
        else {
            return await replacePlaceholders(in: raw, map: map)
        }
        return String(decoding: outData, as: UTF8.self)
    }

    private static func scrubJSON(_ value: Any, map: RedactionMap) async -> Any {
        switch value {
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = await scrubJSON(v, map: map)
            }
            return out
        case let arr as [Any]:
            var out: [Any] = []
            out.reserveCapacity(arr.count)
            for item in arr {
                out.append(await scrubJSON(item, map: map))
            }
            return out
        case let str as String:
            return await replacePlaceholders(in: str, map: map)
        default:
            return value
        }
    }

    // MARK: - Helpers

    /// Build a session id when the caller didn't pass one (the HTTP
    /// API and headless plugin paths don't always set `session_id`).
    ///
    /// The earlier implementation hashed the first system + user
    /// message so two requests in the same conversation could share a
    /// `RedactionMap`. That worked for the chat UI but collided
    /// catastrophically on the HTTP API: two unrelated clients
    /// happening to send the same system prompt + greeting would
    /// share one map and have each other's PII resolve into their
    /// own placeholders on inbound unscrub.
    ///
    /// We now mint a fresh UUID per call. The trade-off: a
    /// non-`session_id`-carrying client loses placeholder stability
    /// across turns (each request gets a fresh map, so prior-turn
    /// placeholders won't resolve on a follow-up). That's the
    /// correct safety posture — silently sharing maps was a real
    /// privacy bug. Clients that need multi-turn redaction should
    /// pass `session_id` (or `parameters.sessionId`) explicitly.
    ///
    /// Package-internal (not `private`) so the H3 regression test
    /// can lock the "fresh UUID per call" contract directly. The
    /// function is a pure factory — no state, no side effects.
    static func fallbackSessionId(for messages: [ChatMessage]) -> String {
        return "pf-anon-\(UUID().uuidString)"
    }

    private static func looksLikePlaceholder(_ token: String) -> Bool {
        guard token.count >= 5,
            token.first == "[",
            token.last == "]"
        else { return false }
        let inner = token.dropFirst().dropLast()
        guard let us = inner.firstIndex(of: "_") else { return false }
        let prefix = inner[..<us]
        let suffix = inner[inner.index(after: us)...]
        guard !prefix.isEmpty, !suffix.isEmpty else { return false }
        for ch in prefix where !(ch.isASCII && ch.isUppercase) { return false }
        for ch in suffix where !(ch.isASCII && ch.isNumber) { return false }
        return true
    }
}
