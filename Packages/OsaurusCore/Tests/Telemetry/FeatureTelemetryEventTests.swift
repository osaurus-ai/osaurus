//
//  FeatureTelemetryEventTests.swift
//  osaurusTests
//
//  Locks the exact event names and property shapes the KPI dashboards query
//  for the product-engagement events defined in `FeatureTelemetry` — most
//  importantly the primary `message_sent` metric. Mirrors the approach in
//  `OnboardingTelemetryEventTests`: a recording `TelemetryService` (granted +
//  started) captures sends synchronously, with no SDK, real key, or
//  `.standard` involvement.
//
//  Also covers the privacy-critical pieces: the remote-id hashing helper, the
//  built-in-vs-remote dimension derivation, the tool-loop de-dup rule, and
//  that feature events stay consent-gated.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct FeatureTelemetryEventTests {

    /// One emitted event, props boxed to `Any` so assertions can cast to
    /// concrete types without naming the Aptabase `Value` protocol.
    private struct Event {
        let name: String
        let props: [String: Any]
    }

    private final class Recorder {
        var events: [Event] = []
    }

    /// Drops the global `total_memory_gb` bucket (attached to every event by
    /// `TelemetryService.track`) so per-event shape assertions stay focused on
    /// the event-specific props.
    private func business(_ props: [String: Any]) -> [String: Any] {
        props.filter { $0.key != "total_memory_gb" && $0.key != "build_channel" }
    }

    /// A granted + started service whose sends are captured.
    private func makeRecordingService() -> (TelemetryService, Recorder, () -> Void) {
        let suiteName = "feature-telemetry-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let recorder = Recorder()
        let service = TelemetryService(
            defaults: defaults,
            emit: { name, props in
                recorder.events.append(Event(name: name, props: props.mapValues { $0 as Any }))
            }
        )
        service.markStartedForTesting()
        service.setEnabled(true)  // granted → emit immediately
        return (service, recorder, { defaults.removePersistentDomain(forName: suiteName) })
    }

    /// Minimal `ModelService` stub — only `id` matters for dimension
    /// derivation; the generation methods are never invoked here.
    private struct StubService: ModelService {
        let id: String
        func isAvailable() -> Bool { true }
        func handles(requestedModel: String?) -> Bool { true }
        func generateOneShot(
            messages: [ChatMessage],
            parameters: GenerationParameters,
            requestedModel: String?
        ) async throws -> String { "" }
        func streamDeltas(
            messages: [ChatMessage],
            parameters: GenerationParameters,
            requestedModel: String?,
            stopSequences: [String]
        ) async throws -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    // MARK: - run_outcome shapes

    @Test func runOutcome_carriesOnlyClosedTokensAndBuckets() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }
        var outcome = ChatRunOutcome(kind: .memoryRefused, tool: "configurator_handoff")
        outcome.facts = [.init(label: "Model", value: "private-model")]
        outcome.memoryPressure = "warning"
        outcome.limitedBy = ["memoryCapacity", "engineCapacity"]
        FeatureTelemetry.runOutcome(outcome, local: true, service: service)

        #expect(rec.events.count == 1)
        #expect(rec.events[0].name == "run_outcome")
        let props = business(rec.events[0].props)
        #expect(props["kind"] as? String == "memory_refused")
        #expect(props["cause"] as? String == "memory")
        #expect(props["local"] as? Bool == true)
        #expect(props["pressure"] as? String == "warning")
        #expect(props["limited_by"] as? String == "engineCapacity,memoryCapacity")
        #expect(Set(props.keys) == ["kind", "cause", "local", "pressure", "limited_by"])
    }

    @Test func runOutcome_interruptedCarriesPhase() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }
        FeatureTelemetry.runOutcome(
            ChatRunOutcome(kind: .interruptedByExit), local: true, phase: "load", service: service)
        let props = business(rec.events[0].props)
        #expect(props["kind"] as? String == "interrupted_by_exit")
        #expect(props["cause"] as? String == "stopped")
        #expect(props["phase"] as? String == "load")
    }

    @Test func runOutcomeRemedy_shape() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }
        FeatureTelemetry.runOutcomeRemedy(kind: "output_limit", remedy: "continue", service: service)
        #expect(rec.events.map(\.name) == ["run_outcome_remedy"])
        let props = business(rec.events[0].props)
        #expect(props["kind"] as? String == "output_limit")
        #expect(props["remedy"] as? String == "continue")
    }

    // MARK: - message_sent shapes

    @Test func messageSent_local_includes_model_and_omits_hash() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        let info = FeatureTelemetry.messageInfo(
            service: StubService(id: "mlx"),
            effectiveModel: "mlx-community/Qwen2.5-7B-4bit",
            source: .chatUI,
            isAgent: false,
            stream: true
        )
        FeatureTelemetry.messageSent(info, service: service)

        #expect(rec.events.count == 1)
        let event = rec.events[0]
        #expect(event.name == "message_sent")
        #expect(event.props["source"] as? String == "chat_ui")
        #expect(event.props["model_source"] as? String == "local")
        #expect(event.props["provider_type"] as? String == "mlx")
        #expect(event.props["model"] as? String == "mlx-community/Qwen2.5-7B-4bit")
        #expect(event.props["is_agent"] as? Bool == false)
        #expect(event.props["stream"] as? Bool == true)
        // A generative local model (not an installed embedding bundle) is
        // chat-capability traffic.
        #expect(event.props["capability"] as? String == "chat")
        // Built-in models never carry a hash.
        #expect(event.props["model_hash"] == nil)
    }

    @Test func messageSent_foundation_uses_foundation_dimensions() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        let info = FeatureTelemetry.messageInfo(
            service: StubService(id: FoundationModelService.serviceId),
            effectiveModel: FoundationModelService.serviceId,
            source: .httpAPI,
            isAgent: false,
            stream: false
        )
        FeatureTelemetry.messageSent(info, service: service)

        let event = rec.events[0]
        #expect(event.props["source"] as? String == "http_api")
        #expect(event.props["model_source"] as? String == "foundation")
        #expect(event.props["provider_type"] as? String == "foundation")
        #expect(event.props["model"] as? String == "foundation")
        #expect(event.props["model_hash"] == nil)
        #expect(event.props["stream"] as? Bool == false)
        #expect(event.props["capability"] as? String == "chat")
    }

    /// Remote routes must NOT carry the raw model id in plaintext; they carry
    /// the closed-enum provider type plus a hash for distinct-counting.
    @Test func messageSent_remote_omits_model_and_carries_hash() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        let remoteModel = "acme-internal/legal-bot"
        let info = MessageTelemetryInfo(
            source: FeatureTelemetry.sourceToken(.plugin),
            modelSource: "remote",
            model: nil,
            providerType: "openai",
            modelHash: TelemetryService.anonymizedRemoteId(remoteModel),
            isAgent: true,
            stream: true
        )
        FeatureTelemetry.messageSent(info, service: service)

        let event = rec.events[0]
        #expect(event.props["source"] as? String == "plugin")
        #expect(event.props["model_source"] as? String == "remote")
        #expect(event.props["provider_type"] as? String == "openai")
        #expect(event.props["is_agent"] as? Bool == true)
        // The raw remote model id must never be present.
        #expect(event.props["model"] == nil)
        let hash = event.props["model_hash"] as? String
        #expect(hash != nil)
        #expect(hash != remoteModel)
        // Remote routes are always chat-capability traffic (the default).
        #expect(event.props["capability"] as? String == "chat")
    }

    // MARK: - capability dimension (model-TYPE check, not a name denylist)

    /// Builds an on-disk bundle directory with the given config.json so the
    /// classifier resolves it exactly like a real HF-cache/LM Studio import.
    private func makeBundle(config: [String: Any]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feature-telemetry-bundle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: config)
            .write(to: dir.appendingPathComponent("config.json"))
        return dir
    }

    /// Encoder-only bundles are classified `embedding` from config.json
    /// (`model_type` / `architectures`) — never from the model NAME, so a
    /// new potion size or a lowercase id variant can't reopen the hole a
    /// name denylist would leave.
    @Test func localModelCapability_classifies_embedding_bundle_by_model_type() throws {
        // minishlab/potion-* style model2vec static embedding bundle.
        let embeddingDir = try makeBundle(config: [
            "model_type": "model2vec",
            "architectures": ["StaticModel"],
        ])
        defer { try? FileManager.default.removeItem(at: embeddingDir) }

        #expect(
            FeatureTelemetry.localModelCapability(
                "minishlab/potion-base-32m",
                resolveBundleDirectory: { _ in embeddingDir }
            ) == "embedding"
        )
    }

    @Test func localModelCapability_keeps_generative_bundles_chat() throws {
        let chatDir = try makeBundle(config: [
            "model_type": "qwen2",
            "architectures": ["Qwen2ForCausalLM"],
        ])
        defer { try? FileManager.default.removeItem(at: chatDir) }

        #expect(
            FeatureTelemetry.localModelCapability(
                "mlx-community/Qwen2.5-7B-4bit",
                resolveBundleDirectory: { _ in chatDir }
            ) == "chat"
        )
    }

    /// An id that can't be resolved to an installed bundle stays `chat` —
    /// the classifier must never hide generative traffic behind a lookup
    /// miss.
    @Test func localModelCapability_defaults_to_chat_when_bundle_unresolvable() {
        #expect(
            FeatureTelemetry.localModelCapability(
                "not-installed/model",
                resolveBundleDirectory: { _ in nil }
            ) == "chat"
        )
    }

    // MARK: - brain_source dimension + persistence

    @Test func messageSent_includes_brain_source_when_present() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        let info = MessageTelemetryInfo(
            source: "chat_ui",
            modelSource: "remote",
            model: nil,
            providerType: "osaurusRouter",
            modelHash: nil,
            isAgent: false,
            stream: true,
            brainSource: "hosted"
        )
        FeatureTelemetry.messageSent(info, service: service)

        #expect(rec.events[0].props["brain_source"] as? String == "hosted")
    }

    @Test func messageSent_omits_brain_source_when_absent() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        // Default init leaves `brainSource` nil (non-chat sources only —
        // chat-UI sends always derive a value via `messageInfo`).
        let info = MessageTelemetryInfo(
            source: "http_api",
            modelSource: "local",
            model: "mlx-community/Qwen2.5-7B-4bit",
            providerType: "mlx",
            modelHash: nil,
            isAgent: false,
            stream: false
        )
        FeatureTelemetry.messageSent(info, service: service)

        #expect(rec.events[0].props["brain_source"] == nil)
    }

    /// Isolated defaults suite for brain-source persistence tests.
    private func makeBrainDefaults() -> (UserDefaults, () -> Void) {
        let suiteName = "feature-telemetry-brain-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @Test func recordOnboardingBrainSource_persists_and_does_not_clobber() {
        let (defaults, cleanup) = makeBrainDefaults()
        defer { cleanup() }

        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == nil)

        FeatureTelemetry.recordOnboardingBrainSource("hosted", defaults: defaults)
        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == "hosted")

        // A nil or empty write must not wipe a prior choice.
        FeatureTelemetry.recordOnboardingBrainSource(nil, defaults: defaults)
        FeatureTelemetry.recordOnboardingBrainSource("", defaults: defaults)
        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == "hosted")
    }

    /// The vocabulary is a dashboard contract; a silent token rename would
    /// fork the dimension.
    @Test func brainSource_fallback_tokens_match_the_documented_contract() {
        #expect(FeatureTelemetry.brainSourceNone == "none")
        #expect(FeatureTelemetry.brainSourcePreChoice == "pre_choice")
        #expect(FeatureTelemetry.brainSourceUnknown == "unknown")
    }

    /// An onboarding run that ends without a commit records `none`, but only
    /// when nothing was persisted yet — a later early-closed re-run can't
    /// clobber a real choice (or a legacy `pre_choice` stamp).
    @Test func recordOnboardingBrainSourceAbsent_writes_none_only_when_unset() {
        let (defaults, cleanup) = makeBrainDefaults()
        defer { cleanup() }

        FeatureTelemetry.recordOnboardingBrainSourceAbsent(defaults: defaults)
        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == "none")

        // A real commit on a later run overwrites the `none` placeholder…
        FeatureTelemetry.recordOnboardingBrainSource("local", defaults: defaults)
        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == "local")

        // …but another early-closed run never clobbers the real choice.
        FeatureTelemetry.recordOnboardingBrainSourceAbsent(defaults: defaults)
        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == "local")
    }

    /// Launch migration: only installs that completed onboarding before the
    /// brain choice existed get the `pre_choice` stamp — fresh installs and
    /// installs with a recorded choice are untouched. Idempotent.
    @Test func stampLegacyBrainSource_stamps_only_completed_installs_without_choice() {
        let (defaults, cleanup) = makeBrainDefaults()
        defer { cleanup() }

        // Fresh install (onboarding never completed) → nothing stamped;
        // onboarding's own writers handle it.
        FeatureTelemetry.stampLegacyBrainSourceIfNeeded(defaults: defaults)
        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == nil)

        // Legacy install: onboarding completed, no choice recorded.
        defaults.set(true, forKey: "hasCompletedOnboarding")
        FeatureTelemetry.stampLegacyBrainSourceIfNeeded(defaults: defaults)
        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == "pre_choice")

        // Idempotent across launches.
        FeatureTelemetry.stampLegacyBrainSourceIfNeeded(defaults: defaults)
        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == "pre_choice")

        // A real re-run commit still wins, and the stamp never reverts it.
        FeatureTelemetry.recordOnboardingBrainSource("provider_key", defaults: defaults)
        FeatureTelemetry.stampLegacyBrainSourceIfNeeded(defaults: defaults)
        #expect(FeatureTelemetry.persistedBrainSource(defaults: defaults) == "provider_key")
    }

    /// Chat-UI sends must always carry a `brain_source` value: the persisted
    /// choice when one exists, the explicit `unknown` fallback otherwise —
    /// omission would silently reopen the coverage gap. Non-chat sources
    /// stay bare.
    @Test func messageInfo_brain_source_is_total_for_chat_ui_sends() {
        let (defaults, cleanup) = makeBrainDefaults()
        defer { cleanup() }

        let unknownInfo = FeatureTelemetry.messageInfo(
            service: StubService(id: "mlx"),
            effectiveModel: "mlx-community/Qwen2.5-7B-4bit",
            source: .chatUI,
            isAgent: false,
            stream: true,
            defaults: defaults
        )
        #expect(unknownInfo.brainSource == "unknown")

        FeatureTelemetry.recordOnboardingBrainSource("hosted", defaults: defaults)
        let hostedInfo = FeatureTelemetry.messageInfo(
            service: StubService(id: "mlx"),
            effectiveModel: "mlx-community/Qwen2.5-7B-4bit",
            source: .chatUI,
            isAgent: false,
            stream: true,
            defaults: defaults
        )
        #expect(hostedInfo.brainSource == "hosted")

        // The dimension would be misleading on HTTP-API/plugin traffic.
        let apiInfo = FeatureTelemetry.messageInfo(
            service: StubService(id: "mlx"),
            effectiveModel: "mlx-community/Qwen2.5-7B-4bit",
            source: .httpAPI,
            isAgent: false,
            stream: true,
            defaults: defaults
        )
        #expect(apiInfo.brainSource == nil)
    }

    // MARK: - Prepaid balance / top-up

    @Test func balanceTopUp_events_emit_with_no_props() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.balanceTopUpInitiated(service: service)
        FeatureTelemetry.balanceTopUpSucceeded(service: service)

        #expect(rec.events.map(\.name) == ["balance_topup_initiated", "balance_topup_succeeded"])
        #expect(business(rec.events[0].props).isEmpty)
        #expect(business(rec.events[1].props).isEmpty)
    }

    @Test func sandboxProvisionFailure_emitsOnlyClosedDimensions() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.sandboxProvisionFailure(
            category: "runtime_start_failed",
            backend: "vm",
            phase: "runtime_start",
            errorClass: "posix_eexist",
            trigger: "launch_autostart",
            coldStart: false,
            service: service
        )

        #expect(rec.events.count == 1)
        #expect(rec.events[0].name == "sandbox_provision_failure")
        let props = business(rec.events[0].props)
        #expect(props.count == 6)
        #expect(props["category"] as? String == "runtime_start_failed")
        #expect(props["backend"] as? String == "vm")
        #expect(props["phase"] as? String == "runtime_start")
        #expect(props["error_class"] as? String == "posix_eexist")
        #expect(props["trigger"] as? String == "launch_autostart")
        #expect(props["cold_start"] as? Bool == false)
        // Every value is a token from a closed set — no message, path, or
        // agent identity can be smuggled through these dimensions.
        #expect(
            SandboxToolRegistrar.failureErrorClasses.contains(props["error_class"] as! String)
        )
        #expect(
            SandboxToolRegistrar.RegistrationTrigger(rawValue: props["trigger"] as! String) != nil
        )
    }

    // MARK: - Remote-id hashing

    @Test func anonymizedRemoteId_is_deterministic_truncated_and_not_raw() {
        let raw = "acme-internal/legal-bot"
        let a = TelemetryService.anonymizedRemoteId(raw)
        let b = TelemetryService.anonymizedRemoteId(raw)

        // Deterministic so the same custom model groups across users.
        #expect(a == b)
        // Truncated to 12 hex chars and never the raw string.
        #expect(a.count == 12)
        #expect(a != raw)
        #expect(a.allSatisfy { $0.isHexDigit })
        // Whitespace is normalized before hashing.
        #expect(TelemetryService.anonymizedRemoteId("  \(raw)  ") == a)
        // Distinct inputs hash differently.
        #expect(TelemetryService.anonymizedRemoteId("other/model") != a)
    }

    // MARK: - Tool-loop de-dup rule

    @Test func isPrimaryUserTurn_true_only_for_trailing_user_message() {
        // Fresh user turn → counts.
        #expect(
            FeatureTelemetry.isPrimaryUserTurn([
                ChatMessage(role: "system", content: "sys"),
                ChatMessage(role: "user", content: "hello"),
            ]) == true
        )
        // Tool-loop continuation (ends in a tool result) → excluded.
        #expect(
            FeatureTelemetry.isPrimaryUserTurn([
                ChatMessage(role: "user", content: "hello"),
                ChatMessage(role: "assistant", content: nil, tool_calls: nil, tool_call_id: nil),
                ChatMessage(role: "tool", content: "result"),
            ]) == false
        )
        // Assistant-trailing (prefill continuation) → excluded.
        #expect(
            FeatureTelemetry.isPrimaryUserTurn([
                ChatMessage(role: "user", content: "hello"),
                ChatMessage(role: "assistant", content: "partial"),
            ]) == false
        )
        // Empty → excluded.
        #expect(FeatureTelemetry.isPrimaryUserTurn([]) == false)
    }

    // MARK: - First-run activation one-shots

    /// Isolated defaults suite for the persisted one-shot flags.
    private func makeFlagDefaults() -> (UserDefaults, () -> Void) {
        let suiteName = "feature-telemetry-flags-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @Test func firstTimeChatShown_is_silent_until_armed_then_fires_once() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }
        let (flags, flagCleanup) = makeFlagDefaults()
        defer { flagCleanup() }

        // Not armed (no onboarding completion) → nothing.
        FeatureTelemetry.firstTimeChatShown(service: service, defaults: flags)
        #expect(rec.events.isEmpty)

        // Armed by onboarding completion → exactly one emit, then silent.
        FeatureTelemetry.armFirstTimeChatShown(defaults: flags)
        FeatureTelemetry.firstTimeChatShown(service: service, defaults: flags)
        FeatureTelemetry.firstTimeChatShown(service: service, defaults: flags)

        #expect(rec.events.count == 1)
        #expect(rec.events[0].name == "first_time_chat_shown")
        #expect(business(rec.events[0].props).isEmpty)
    }

    /// Re-running onboarding (help button, version bump) must NOT fire the
    /// event again — it is strictly once per install.
    @Test func firstTimeChatShown_does_not_rearm_after_firing() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }
        let (flags, flagCleanup) = makeFlagDefaults()
        defer { flagCleanup() }

        FeatureTelemetry.armFirstTimeChatShown(defaults: flags)
        FeatureTelemetry.firstTimeChatShown(service: service, defaults: flags)
        FeatureTelemetry.armFirstTimeChatShown(defaults: flags)
        FeatureTelemetry.firstTimeChatShown(service: service, defaults: flags)

        #expect(rec.events.count == 1)
    }

    @Test func firstTimeChatUsed_fires_exactly_once_ever() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }
        let (flags, flagCleanup) = makeFlagDefaults()
        defer { flagCleanup() }

        FeatureTelemetry.firstTimeChatUsed(service: service, defaults: flags)
        FeatureTelemetry.firstTimeChatUsed(service: service, defaults: flags)

        #expect(rec.events.count == 1)
        #expect(rec.events[0].name == "first_time_chat_used")
        #expect(business(rec.events[0].props).isEmpty)
    }

    // MARK: - Consent gating

    @Test func feature_events_drop_when_consent_declined() {
        let suiteName = "feature-telemetry-declined-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = Recorder()
        let service = TelemetryService(
            defaults: defaults,
            emit: { name, props in
                recorder.events.append(Event(name: name, props: props.mapValues { $0 as Any }))
            }
        )
        service.markStartedForTesting()
        service.setEnabled(false)  // declined → drop

        FeatureTelemetry.serverStarted(service: service)
        FeatureTelemetry.agentCreated(numberOfAgents: 3, service: service)
        FeatureTelemetry.modelDownloaded(
            model: "mlx-community/Qwen2.5-7B-4bit",
            parameterCount: "7B",
            quantization: "4-bit",
            isVLM: false,
            service: service
        )

        #expect(recorder.events.isEmpty)
    }

    // MARK: - Feature-adoption shapes

    @Test func modelDownloaded_emits_catalog_descriptors() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.modelDownloaded(
            model: "mlx-community/Qwen2.5-7B-4bit",
            parameterCount: "7B",
            quantization: "4-bit",
            isVLM: true,
            service: service
        )

        let event = rec.events[0]
        #expect(event.name == "model_downloaded")
        #expect(event.props["model"] as? String == "mlx-community/Qwen2.5-7B-4bit")
        #expect(event.props["param_count"] as? String == "7B")
        #expect(event.props["quantization"] as? String == "4-bit")
        #expect(event.props["is_vlm"] as? Bool == true)
    }

    @Test func providerAdded_events_carry_only_type_and_transport() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.remoteProviderAdded(providerType: "anthropic", service: service)
        FeatureTelemetry.mcpProviderAdded(transport: "stdio", service: service)
        FeatureTelemetry.agentRun(source: "dispatch", service: service)

        #expect(rec.events[0].name == "remote_provider_added")
        #expect(rec.events[0].props["provider_type"] as? String == "anthropic")
        #expect(business(rec.events[0].props).count == 1)

        #expect(rec.events[1].name == "mcp_provider_added")
        #expect(rec.events[1].props["transport"] as? String == "stdio")
        #expect(business(rec.events[1].props).count == 1)

        #expect(rec.events[2].name == "agent_run")
        #expect(rec.events[2].props["source"] as? String == "dispatch")
    }

    @Test func agentCreated_carries_agent_count_and_origin() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.agentCreated(numberOfAgents: 4, service: service)
        FeatureTelemetry.agentCreated(numberOfAgents: 9, origin: "team_seed", service: service)

        let event = rec.events[0]
        #expect(event.name == "agent_created")
        #expect(event.props["number_of_agents"] as? Int == 4)
        #expect(event.props["origin"] as? String == "user")
        #expect(business(event.props).count == 2)
        #expect(rec.events[1].props["origin"] as? String == "team_seed")
    }

    @Test func agentCreationOrigin_maps_config_callers() {
        #expect(FeatureTelemetry.agentCreationOrigin(for: .templateInstall(templateId: "x")) == "template_install")
        #expect(FeatureTelemetry.agentCreationOrigin(for: .fileImport) == "import")
        #expect(FeatureTelemetry.agentCreationOrigin(for: .configurator(sessionId: "s")) == "config")
        #expect(FeatureTelemetry.agentCreationOrigin(for: .adminAPI) == "config")
        #expect(FeatureTelemetry.agentCreationOrigin(for: nil) == "config")
    }

    // MARK: - message_sent source precedence

    @Test func messageSourceToken_prefers_workflow_then_subagent_then_synced_device() {
        func token(_ w: Bool, _ s: Bool, _ d: Bool) -> String {
            FeatureTelemetry.messageSourceToken(base: .chatUI, inWorkflow: w, isSubagent: s, forSyncedDevice: d)
        }
        #expect(token(false, false, false) == "chat_ui")
        #expect(token(true, true, true) == "workflow")
        #expect(token(false, true, true) == "subagent")
        #expect(token(false, false, true) == "synced_device")
        #expect(
            FeatureTelemetry.messageSourceToken(
                base: .httpAPI, inWorkflow: false, isSubagent: false, forSyncedDevice: false) == "http_api")
    }

    @Test func messageInfo_drops_brain_source_off_chat_ui() {
        let workflowStep = FeatureTelemetry.messageInfo(
            service: StubService(id: "mlx"), effectiveModel: "m", source: .chatUI,
            isAgent: false, stream: true, inWorkflow: true)
        #expect(workflowStep.source == "workflow")
        #expect(workflowStep.brainSource == nil)

        let helper = FeatureTelemetry.messageInfo(
            service: StubService(id: "mlx"), effectiveModel: "m", source: .chatUI,
            isAgent: false, stream: true, isSubagent: true)
        #expect(helper.source == "subagent")
        #expect(helper.brainSource == nil)

        let chat = FeatureTelemetry.messageInfo(
            service: StubService(id: "mlx"), effectiveModel: "m", source: .chatUI, isAgent: false, stream: true)
        #expect(chat.source == "chat_ui")
        #expect(chat.brainSource != nil)
    }

    // MARK: - 1.0 feature events

    @Test func workflowAndAutomationEvents_carry_closed_tokens() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.workflowRunStarted(caller: "test", resumed: false, service: service)
        FeatureTelemetry.workflowRunFinished(caller: "test", status: "completed", duration: 42, service: service)
        FeatureTelemetry.workflowRunFinished(caller: "event", status: "failed", duration: nil, service: service)
        FeatureTelemetry.workflowDraftStarted(origin: "inline", service: service)
        FeatureTelemetry.workflowsOpened(page: "home", service: service)
        FeatureTelemetry.automationCreated(trigger: "schedule", origin: "user", service: service)
        FeatureTelemetry.automationRunFinished(trigger: "folder", status: "succeeded", service: service)

        #expect(
            rec.events.map(\.name) == [
                "workflow_run_started", "workflow_run_finished", "workflow_run_finished",
                "workflow_draft_started", "workflows_opened", "automation_created", "automation_run_finished",
            ])
        #expect(business(rec.events[0].props).count == 2)
        #expect(rec.events[0].props["resumed"] as? Bool == false)
        #expect(rec.events[1].props["duration_bucket"] as? String == "10_60s")
        #expect(rec.events[2].props["duration_bucket"] as? String == "none")
        #expect(business(rec.events[1].props).count == 6)
        #expect(rec.events[1].props["run_kind"] as? String == "installed")
        #expect(rec.events[1].props["failure_kind"] == nil)
        #expect(rec.events[3].props["origin"] as? String == "inline")
        #expect(rec.events[4].props["page"] as? String == "home")
        #expect(business(rec.events[5].props).count == 2)
        #expect(rec.events[6].props["status"] as? String == "succeeded")
    }

    @Test func workflowRunFinished_failure_carries_closed_failure_tokens() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.workflowRunFinished(
            caller: "orchestrator", status: "failed", duration: 3, runKind: "wrapper", resumed: true, retry: false,
            sinceLaunch: 45,
            failure: .init(
                stage: "step", kind: "provider_disconnected", errorType: "RemoteProviderUnavailable.connectFailed",
                fixIn: "setup", stepKind: "agent", stepsDone: 0, modelSource: "remote", providerType: "osaurus"),
            service: service)
        FeatureTelemetry.workflowRunFinished(
            caller: "agent", status: "failed", duration: 3,
            failure: .init(
                stage: "step", kind: "Free text from a plugin", errorType: "Some/Path Type", fixIn: "workflow",
                stepKind: nil, stepsDone: 7, modelSource: nil, providerType: nil),
            service: service)

        let props = rec.events[0].props
        #expect(props["run_kind"] as? String == "wrapper")
        #expect(props["resumed"] as? Bool == true)
        #expect(props["retry"] as? Bool == false)
        #expect(props["since_launch_bucket"] as? String == "lt_2m")
        #expect(props["duration_bucket"] as? String == "lt_10s")
        #expect(props["failure_stage"] as? String == "step")
        #expect(props["failure_kind"] as? String == "provider_disconnected")
        #expect(props["error_type"] as? String == "RemoteProviderUnavailable.connectFailed")
        #expect(props["fix_in"] as? String == "setup")
        #expect(props["step_kind"] as? String == "agent")
        #expect(props["steps_done"] as? String == "0")
        #expect(props["model_source"] as? String == "remote")
        #expect(props["provider_type"] as? String == "osaurus")

        let sanitized = rec.events[1].props
        #expect(sanitized["failure_kind"] as? String == "other")
        #expect(sanitized["error_type"] as? String == "other")
        #expect(sanitized["steps_done"] as? String == "6_plus")
        #expect(sanitized["step_kind"] == nil)
        #expect(sanitized["model_source"] == nil)
    }

    @Test func workflowRunFinished_attributes_the_failed_step() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.workflowRunFinished(
            caller: "event", status: "failed", duration: 3, nodeCount: 4, trigger: "schedule",
            failure: .init(
                stage: "step", kind: "subagent_failed", errorType: "ClassifiedNodeFailure", fixIn: "setup",
                stepKind: "agent", stepsDone: 1, modelSource: "local", providerType: nil,
                subagentReason: "admission_capacity", agentTarget: "helper_research", toolName: "agent",
                failedNodeIndex: 1),
            service: service)
        FeatureTelemetry.workflowRunFinished(
            caller: "event", status: "failed", duration: 3, nodeCount: 1, trigger: "Folder Watch!",
            failure: .init(
                stage: "step", kind: "permission_denied", errorType: "WorkflowNodeError", fixIn: "settings",
                stepKind: "tool", stepsDone: 0, modelSource: nil, providerType: nil,
                subagentReason: "free text reason", agentTarget: "My Agent", toolName: "calendar_list_events",
                failedNodeIndex: 0, permission: "calendar", permissionOutcome: "not_answered"),
            service: service)
        FeatureTelemetry.workflowRunFinished(caller: "user", status: "completed", duration: 3, service: service)

        let agent = rec.events[0].props
        #expect(agent["node_count"] as? String == "2_5")
        #expect(agent["trigger"] as? String == "schedule")
        #expect(agent["subagent_reason"] as? String == "admission_capacity")
        #expect(agent["agent_target"] as? String == "helper_research")
        #expect(agent["tool_name"] as? String == "agent")
        #expect(agent["failed_node_index"] as? String == "1")
        #expect(agent["permission"] == nil)

        let tool = rec.events[1].props
        #expect(tool["node_count"] as? String == "1")
        #expect(tool["trigger"] as? String == "other")
        #expect(tool["subagent_reason"] as? String == "other")
        #expect(tool["agent_target"] as? String == "other")
        #expect(tool["tool_name"] as? String == "calendar_list_events")
        #expect(tool["failed_node_index"] as? String == "0")
        #expect(tool["permission"] as? String == "calendar")
        #expect(tool["permission_outcome"] as? String == "not_answered")

        let done = rec.events[2].props
        for key in ["node_count", "trigger", "subagent_reason", "agent_target", "tool_name", "failed_node_index"] {
            #expect(done[key] == nil, "\(key)")
        }
    }

    @Test func automationRunFinished_carries_action_reason_and_the_runs_failure() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.automationRunFinished(
            trigger: "schedule", status: "failed", action: "workflow", reason: "workflow_failed",
            failure: NodeRunFailure(kind: "provider_disconnected", retryable: true, errorType: "", fixIn: .setup),
            service: service)
        FeatureTelemetry.automationRunFinished(
            trigger: "webhook", status: "cancelled", action: "agent", reason: "rule_mismatch:sender is not on the list",
            service: service)
        FeatureTelemetry.automationRunFinished(
            trigger: "folder", status: "failed", action: "prompt", reason: "Free text: a plugin said no",
            service: service)

        let failed = rec.events[0].props
        #expect(failed["action"] as? String == "workflow")
        #expect(failed["reason"] as? String == "workflow_failed")
        #expect(failed["failure_kind"] as? String == "provider_disconnected")
        #expect(failed["error_type"] as? String == "unknown")
        #expect(rec.events[1].props["reason"] as? String == "rule_mismatch")
        #expect(rec.events[1].props["failure_kind"] == nil)
        #expect(rec.events[2].props["reason"] as? String == "other")
    }

    @Test func workflowRunRefused_has_documented_shape() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.workflowRunRefused(
            caller: "orchestrator", target: "wrapper", reason: "no_model", sinceLaunch: 30, service: service)
        FeatureTelemetry.workflowRunRefused(
            caller: "orchestrator", target: "wrapper", reason: "needs_setup", agentTarget: "custom",
            setupBlocker: "working_folder", sinceLaunch: 900, service: service)

        #expect(rec.events.map(\.name) == ["workflow_run_refused", "workflow_run_refused"])
        #expect(business(rec.events[0].props).count == 4)
        #expect(rec.events[0].props["reason"] as? String == "no_model")
        #expect(rec.events[0].props["target"] as? String == "wrapper")
        #expect(rec.events[0].props["since_launch_bucket"] as? String == "lt_2m")
        #expect(rec.events[0].props["agent_target"] == nil)
        #expect(rec.events[1].props["agent_target"] as? String == "custom")
        #expect(rec.events[1].props["setup_blocker"] as? String == "working_folder")
        #expect(rec.events[1].props["since_launch_bucket"] as? String == "10_60m")
    }

    @Test func setupBlockerToken_folds_requirement_kinds() {
        #expect(FeatureTelemetry.setupBlockerToken(TemplateRequirement.Kind.model.rawValue) == "model")
        #expect(FeatureTelemetry.setupBlockerToken(TemplateRequirement.Kind.mediaModel.rawValue) == "model")
        #expect(FeatureTelemetry.setupBlockerToken(TemplateRequirement.Kind.folder.rawValue) == "working_folder")
        #expect(
            FeatureTelemetry.setupBlockerToken(TemplateRequirement.Kind.workingFolder.rawValue) == "working_folder")
        #expect(
            FeatureTelemetry.setupBlockerToken(TemplateRequirement.Kind.systemPermission.rawValue)
                == "system_permission")
        #expect(FeatureTelemetry.setupBlockerToken("a plugin's own kind") == "other")
    }

    @Test func deviceTemplateAccountAndSharingEvents_have_documented_shapes() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.phonePaired(service: service)
        FeatureTelemetry.phoneUnpaired(via: "phone", service: service)
        FeatureTelemetry.syncDevicePaired(platform: "iphone", service: service)
        FeatureTelemetry.syncDeviceRemoved(rotatedKeys: true, service: service)
        FeatureTelemetry.templateShared(kind: "agent", visibility: "public", bundledPublished: 2, service: service)
        FeatureTelemetry.templateImported(kind: "workflow", origin: "file", result: "new", service: service)
        FeatureTelemetry.loginWithOsaurus(outcome: "signed_in", service: service)
        FeatureTelemetry.accessKeyCreated(service: service)
        FeatureTelemetry.accessKeyRevoked(service: service)
        FeatureTelemetry.credentialSaved(scope: "agent", origin: "user", service: service)
        FeatureTelemetry.credentialDeleted(scope: "shared", service: service)
        FeatureTelemetry.instanceCreated(service: service)
        FeatureTelemetry.instanceSwitched(service: service)
        FeatureTelemetry.instanceDeleted(mode: "after_relaunch", service: service)
        FeatureTelemetry.workspaceCreated(via: "checkout", service: service)
        FeatureTelemetry.workspaceJoined(service: service)
        FeatureTelemetry.workspaceAgentShared(service: service)
        FeatureTelemetry.guestAccessRevoked(state: "unused_link", service: service)
        FeatureTelemetry.sharedAgentAdded(service: service)
        FeatureTelemetry.teamSeeded(
            source: "fresh_install", teammates: 4, workflows: 5, developerMac: false, service: service)

        let byName = Dictionary(uniqueKeysWithValues: rec.events.map { ($0.name, business($0.props)) })
        #expect(byName.count == 20)
        #expect(byName["phone_paired"]?.isEmpty == true)
        #expect(byName["phone_unpaired"]?["via"] as? String == "phone")
        #expect(byName["sync_device_paired"]?["platform"] as? String == "iphone")
        #expect(byName["sync_device_removed"]?["rotated_keys"] as? Bool == true)
        #expect(byName["template_shared"]?.count == 3)
        #expect(byName["template_shared"]?["bundled_published"] as? Int == 2)
        #expect(byName["template_imported"]?.count == 3)
        #expect(byName["login_with_osaurus"]?["outcome"] as? String == "signed_in")
        #expect(byName["access_key_created"]?.isEmpty == true)
        #expect(byName["access_key_revoked"]?.isEmpty == true)
        #expect(byName["credential_saved"]?.count == 2)
        #expect(byName["credential_deleted"]?["scope"] as? String == "shared")
        #expect(byName["space_created"]?.isEmpty == true)
        #expect(byName["space_switched"]?.isEmpty == true)
        #expect(byName["space_deleted"]?["mode"] as? String == "after_relaunch")
        #expect(byName["workspace_created"]?["via"] as? String == "checkout")
        #expect(byName["workspace_joined"]?.isEmpty == true)
        #expect(byName["workspace_agent_shared"]?.isEmpty == true)
        #expect(byName["guest_access_revoked"]?["state"] as? String == "unused_link")
        #expect(byName["shared_agent_added"]?.isEmpty == true)
        #expect(byName["team_seeded"]?.count == 4)
        #expect(byName["team_seeded"]?["developer_mac"] as? Bool == false)
    }

    @Test func newFeatureEvents_drop_when_consent_declined() {
        let suiteName = "feature-telemetry-declined-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var sent: [String] = []
        let service = TelemetryService(defaults: defaults, emit: { name, _ in sent.append(name) })
        service.markStartedForTesting()
        service.setEnabled(false)

        FeatureTelemetry.workflowRunStarted(caller: "user", resumed: false, service: service)
        FeatureTelemetry.automationCreated(trigger: "schedule", origin: "user", service: service)
        FeatureTelemetry.phonePaired(service: service)
        FeatureTelemetry.workspaceCreated(via: "direct", service: service)

        #expect(sent.isEmpty)
    }

    @Test func templateImportResult_tokens_cover_every_disposition() {
        #expect(TemplateImportSheet.importResultToken(.new, keepBoth: false) == "new")
        #expect(TemplateImportSheet.importResultToken(nil, keepBoth: false) == "new")
        #expect(TemplateImportSheet.importResultToken(.alreadyPresent, keepBoth: false) == "already_present")
        #expect(TemplateImportSheet.importResultToken(.update(fromVersion: 1), keepBoth: false) == "update")
        #expect(TemplateImportSheet.importResultToken(.older(localLatest: 3), keepBoth: false) == "older")
        #expect(TemplateImportSheet.importResultToken(.conflict, keepBoth: true) == "copy")
        #expect(TemplateImportSheet.importResultToken(.conflict, keepBoth: false) == "replace")
        #expect(TemplateImportSheet.importResultToken(.signerMismatch(localAddress: "a"), keepBoth: false) == "copy")
    }

    // MARK: - Router announcements dialog

    @Test func announcement_shown_and_clicked_shapes() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.announcementShown(slug: "raptor-launch", service: service)
        FeatureTelemetry.announcementClicked(
            slug: "raptor-launch", action: "cta", ctaKind: "external_url", ctaIndex: 0, service: service
        )
        FeatureTelemetry.announcementClicked(slug: "raptor-launch", action: "dismiss", service: service)

        #expect(
            rec.events.map(\.name) == [
                "announcement_shown",
                "announcement_clicked",
                "announcement_clicked",
            ]
        )
        // The slug is the router-side campaign key; clicked adds the closed
        // action token and, for CTAs, the kind + position of the button.
        // Never the label/body/URL (operator-defined free text).
        #expect(rec.events[0].props["slug"] as? String == "raptor-launch")
        #expect(business(rec.events[0].props).count == 1)
        #expect(rec.events[1].props["slug"] as? String == "raptor-launch")
        #expect(rec.events[1].props["action"] as? String == "cta")
        #expect(rec.events[1].props["cta_kind"] as? String == "external_url")
        #expect(rec.events[1].props["cta_index"] as? Int == 0)
        #expect(business(rec.events[1].props).count == 4)
        #expect(rec.events[2].props["action"] as? String == "dismiss")
        #expect(rec.events[2].props["cta_kind"] == nil)
        #expect(business(rec.events[2].props).count == 2)
    }

    @Test func announcement_events_drop_when_consent_declined() {
        let suiteName = "feature-telemetry-announcement-declined-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = Recorder()
        let service = TelemetryService(
            defaults: defaults,
            emit: { name, props in
                recorder.events.append(Event(name: name, props: props.mapValues { $0 as Any }))
            }
        )
        service.markStartedForTesting()
        service.setEnabled(false)  // declined → drop

        FeatureTelemetry.announcementShown(slug: "raptor-launch", service: service)
        FeatureTelemetry.announcementClicked(slug: "raptor-launch", action: "dismiss", service: service)

        #expect(recorder.events.isEmpty)
    }

    // MARK: - Import history prompt

    @Test func importHistoryPrompt_shown_and_clicked_shapes() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.importHistoryPromptShown(service: service)
        FeatureTelemetry.importHistoryPromptClicked(action: "import", service: service)
        FeatureTelemetry.importHistoryPromptClicked(action: "skip", service: service)

        #expect(
            rec.events.map(\.name) == [
                "import_history_prompt_shown",
                "import_history_prompt_clicked",
                "import_history_prompt_clicked",
            ]
        )
        // Shown carries no event-specific props; clicked carries only the
        // closed two-value action token.
        #expect(business(rec.events[0].props).isEmpty)
        #expect(rec.events[1].props["action"] as? String == "import")
        #expect(business(rec.events[1].props).count == 1)
        #expect(rec.events[2].props["action"] as? String == "skip")
    }

    /// A completed import carries the closed entry-point token and the four
    /// summary counts — never file names, provider formats, or content.
    @Test func chatHistoryImported_carries_source_and_counts_only() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.chatHistoryImported(
            source: "onboarding_prompt",
            imported: 12,
            duplicates: 3,
            unreadable: 1,
            failedFiles: 0,
            service: service
        )

        #expect(rec.events.map(\.name) == ["chat_history_imported"])
        let props = rec.events[0].props
        #expect(props["source"] as? String == "onboarding_prompt")
        #expect(props["imported"] as? Int == 12)
        #expect(props["duplicates"] as? Int == 3)
        #expect(props["unreadable"] as? Int == 1)
        #expect(props["failed_files"] as? Int == 0)
        #expect(business(props).count == 5)
    }

    // MARK: - Settings engagement

    /// `settings_opened` carries exactly the stable tab token and the
    /// activation-join flag — never setting names or values.
    @Test func settingsOpened_carries_tab_token_and_activation_flag() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }
        let (flags, flagCleanup) = makeFlagDefaults()
        defer { flagCleanup() }

        // Before any chat message this install ever sent.
        FeatureTelemetry.settingsOpened(tab: .computerUse, service: service, defaults: flags)

        #expect(rec.events.count == 1)
        #expect(rec.events[0].name == "settings_opened")
        #expect(rec.events[0].props["tab"] as? String == "computer_use")
        #expect(rec.events[0].props["before_first_message"] as? Bool == true)
        #expect(business(rec.events[0].props).count == 2)

        // After the first chat message, the flag flips.
        FeatureTelemetry.firstTimeChatUsed(service: service, defaults: flags)
        FeatureTelemetry.settingsOpened(tab: .models, service: service, defaults: flags)

        let after = rec.events[2]
        #expect(after.name == "settings_opened")
        #expect(after.props["tab"] as? String == "models")
        #expect(after.props["before_first_message"] as? Bool == false)
    }

    /// Every settings tab must map to a non-empty, unique, snake_case token
    /// so the dashboard vocabulary stays closed and stable across sidebar
    /// renames or tab-id migrations.
    @Test func settingsTabToken_covers_every_tab_with_stable_snake_case_tokens() {
        let tokens = ManagementTab.allCases.map(FeatureTelemetry.settingsTabToken)

        #expect(tokens.allSatisfy { !$0.isEmpty })
        #expect(Set(tokens).count == ManagementTab.allCases.count)
        #expect(
            tokens.allSatisfy { token in
                token.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "_" }
            }
        )

        // Pin the tokens most likely to drift: the display-renamed General
        // tab and the camelCase raw values.
        #expect(FeatureTelemetry.settingsTabToken(.settings) == "general")
        #expect(FeatureTelemetry.settingsTabToken(.computerUse) == "computer_use")
        #expect(FeatureTelemetry.settingsTabToken(.imageGeneration) == "image_generation")
        #expect(FeatureTelemetry.settingsTabToken(.agentChannels) == "agent_channels")
    }

    // MARK: - Computer Use funnel

    /// The funnel denominator: one property-less event per invocation.
    @Test func computerUseAttempt_hasNoProperties() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.computerUseAttempt(service: service)

        #expect(rec.events.count == 1)
        #expect(rec.events[0].name == "computer_use_attempt")
        #expect(business(rec.events[0].props).isEmpty)
    }

    /// Pre-loop refusals carry exactly one closed `stage` token — never an
    /// agent id, goal, or message text — and every stage is snake_case.
    @Test func computerUseRefused_carriesClosedStageToken() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        for stage in ComputerUseRefusalStage.allCases {
            FeatureTelemetry.computerUseRefused(stage: stage, service: service)
        }

        #expect(rec.events.count == ComputerUseRefusalStage.allCases.count)
        for (event, stage) in zip(rec.events, ComputerUseRefusalStage.allCases) {
            #expect(event.name == "computer_use_refused")
            let props = business(event.props)
            #expect(props.keys.sorted() == ["stage"])
            #expect(props["stage"] as? String == stage.rawValue)
        }
        #expect(
            ComputerUseRefusalStage.allCases.allSatisfy { stage in
                stage.rawValue.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "_" }
            }
        )
        // Pin the tokens the dashboard segments on.
        #expect(ComputerUseRefusalStage.permissionAccessibility.rawValue == "permission_accessibility")
        #expect(ComputerUseRefusalStage.agentAuth.rawValue == "agent_auth")
        #expect(ComputerUseRefusalStage.modelUnavailable.rawValue == "model_unavailable")
        #expect(ComputerUseRefusalStage.handoffDenied.rawValue == "handoff_denied")
        #expect(ComputerUseRefusalStage.admissionTimeout.rawValue == "admission_timeout")
        #expect(ComputerUseRefusalStage.ramSafety.rawValue == "ram_safety")
        #expect(ComputerUseRefusalStage.recursion.rawValue == "recursion")
    }

    /// `computer_use_run` keeps its original coarse shape and adds the
    /// reliability dimensions: the dominant input route and the "declared
    /// done, nothing observably changed" flag.
    @Test func computerUseRun_shape_includesRouteAndDoneWithoutChange() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        var metrics = ComputerUseRunMetrics()
        metrics.steps = 5
        metrics.actsAttempted = 3
        metrics.verifyChanged = 0
        metrics.unverifiedActs = 3
        metrics.recordRoute(.perPid)
        metrics.recordRoute(.perPid)
        metrics.recordRoute(nil)  // AX action: not a synthesized-input route

        FeatureTelemetry.computerUseRun(metrics, outcome: "done", service: service)

        #expect(rec.events.count == 1)
        #expect(rec.events[0].name == "computer_use_run")
        let props = business(rec.events[0].props)
        #expect(
            props.keys.sorted() == [
                "ax_resolvable", "cloud_vision_used", "confirms_bucket", "done_without_change",
                "had_block", "had_dead_end", "max_tier", "outcome", "route_used", "steps_bucket",
                "unverified_acts_bucket", "verify_pass",
            ]
        )
        #expect(props["route_used"] as? String == "per_pid")
        #expect(props["done_without_change"] as? Bool == true)
        #expect(props["unverified_acts_bucket"] as? String == "1-3")
        #expect(props["verify_pass"] as? String == "low")
    }

    /// `done_without_change` is only the "acted but nothing changed"
    /// signature: a verified run and a pure read run both report `false`.
    @Test func computerUseRun_doneWithoutChange_requiresAnUnverifiedAct() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        var verified = ComputerUseRunMetrics()
        verified.actsAttempted = 2
        verified.verifyChanged = 1
        verified.recordRoute(.skyLight)
        verified.recordRoute(.hidFallback)
        FeatureTelemetry.computerUseRun(verified, outcome: "done", service: service)

        let readOnly = ComputerUseRunMetrics()
        FeatureTelemetry.computerUseRun(readOnly, outcome: "done", service: service)

        var gaveUp = ComputerUseRunMetrics()
        gaveUp.actsAttempted = 1
        FeatureTelemetry.computerUseRun(gaveUp, outcome: "gave_up", service: service)

        #expect(rec.events.count == 3)
        #expect(rec.events[0].props["done_without_change"] as? Bool == false)
        #expect(rec.events[0].props["route_used"] as? String == "mixed")
        #expect(rec.events[1].props["done_without_change"] as? Bool == false)
        #expect(rec.events[1].props["route_used"] as? String == "none")
        #expect(rec.events[2].props["done_without_change"] as? Bool == false)
    }

    // MARK: - Install cohort / age (retention)

    /// Fixed UTC ISO calendar so cohort/age math is deterministic regardless
    /// of the machine's time zone.
    private var utcISO: Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func utc(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        utcISO.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    /// The vocabulary is a dashboard contract; a silent token rename would
    /// fork the dimension.
    @Test func installCohortSource_tokens_match_the_documented_contract() {
        #expect(FeatureTelemetry.installCohortSourceInstall == "install")
        #expect(FeatureTelemetry.installCohortSourceInferred == "inferred")
        #expect(FeatureTelemetry.installCohortSourceUnknown == "unknown")
        #expect(FeatureTelemetry.installAgeCapLabel == "365+")
    }

    /// A fresh install (onboarding never completed) records the launch
    /// moment as its install date, and the stamp is one-shot.
    @Test func stampFirstLaunch_fresh_install_records_now_once() {
        let (defaults, cleanup) = makeFlagDefaults()
        defer { cleanup() }
        let first = utc(2026, 9, 19)

        // A stale data root must not override a genuinely fresh install.
        FeatureTelemetry.stampFirstLaunchIfNeeded(
            now: first,
            birthDates: { [utc(2026, 2, 25)] },
            defaults: defaults
        )
        #expect(FeatureTelemetry.persistedFirstLaunchDate(defaults: defaults) == first)
        #expect(defaults.string(forKey: FeatureTelemetry.installCohortSourceKey) == "install")

        // Never re-stamps — a later launch (even after re-running
        // onboarding) keeps the original cohort.
        defaults.set(false, forKey: "hasCompletedOnboarding")
        FeatureTelemetry.stampFirstLaunchIfNeeded(
            now: utc(2026, 10, 1),
            birthDates: { [utc(2026, 1, 1)] },
            defaults: defaults
        )
        #expect(FeatureTelemetry.persistedFirstLaunchDate(defaults: defaults) == first)
        #expect(defaults.string(forKey: FeatureTelemetry.installCohortSourceKey) == "install")
    }

    /// Existing installs are back-dated from the earliest data-root birth
    /// time — the legacy Application Support root when it is older than the
    /// copied `~/.osaurus`, whichever single root exists otherwise.
    @Test func stampFirstLaunch_existing_install_infers_earliest_birth_date() {
        let now = utc(2026, 9, 19)

        // Legacy root older than the copied active root → legacy wins.
        let (both, cleanupBoth) = makeFlagDefaults()
        defer { cleanupBoth() }
        both.set(true, forKey: "hasCompletedOnboarding")
        FeatureTelemetry.stampFirstLaunchIfNeeded(
            now: now,
            birthDates: { [utc(2026, 2, 25), utc(2025, 11, 3)] },
            defaults: both
        )
        #expect(FeatureTelemetry.persistedFirstLaunchDate(defaults: both) == utc(2025, 11, 3))
        #expect(both.string(forKey: FeatureTelemetry.installCohortSourceKey) == "inferred")

        // Only one root present → that root.
        let (one, cleanupOne) = makeFlagDefaults()
        defer { cleanupOne() }
        one.set(true, forKey: "hasCompletedOnboarding")
        FeatureTelemetry.stampFirstLaunchIfNeeded(
            now: now,
            birthDates: { [utc(2026, 2, 25)] },
            defaults: one
        )
        #expect(FeatureTelemetry.persistedFirstLaunchDate(defaults: one) == utc(2026, 2, 25))
        #expect(one.string(forKey: FeatureTelemetry.installCohortSourceKey) == "inferred")

        // A birth time in the future (clock skew) is ignored, never used.
        let (skew, cleanupSkew) = makeFlagDefaults()
        defer { cleanupSkew() }
        skew.set(true, forKey: "hasCompletedOnboarding")
        FeatureTelemetry.stampFirstLaunchIfNeeded(
            now: now,
            birthDates: { [utc(2027, 1, 1), utc(2026, 6, 3)] },
            defaults: skew
        )
        #expect(FeatureTelemetry.persistedFirstLaunchDate(defaults: skew) == utc(2026, 6, 3))
    }

    /// Existing install with no readable data root: stamp `now`, but label
    /// it `unknown` so dashboards can exclude it instead of treating the
    /// upgrade launch as a real install date.
    @Test func stampFirstLaunch_existing_install_without_roots_is_unknown() {
        let (defaults, cleanup) = makeFlagDefaults()
        defer { cleanup() }
        defaults.set(true, forKey: "hasCompletedOnboarding")
        let now = utc(2026, 9, 19)

        FeatureTelemetry.stampFirstLaunchIfNeeded(now: now, birthDates: { [] }, defaults: defaults)

        #expect(FeatureTelemetry.persistedFirstLaunchDate(defaults: defaults) == now)
        #expect(defaults.string(forKey: FeatureTelemetry.installCohortSourceKey) == "unknown")
    }

    /// The real resolver only ever returns readable birth times and never
    /// throws or invents a date for a missing path.
    @Test func defaultInstallBirthDates_returns_only_readable_roots() {
        let dates = FeatureTelemetry.defaultInstallBirthDates()
        #expect(dates.count <= 2)
        #expect(dates.allSatisfy { $0 <= Date() })
    }

    @Test func installCohort_formats_iso_week_across_year_boundary() {
        // 2026-09-19 is a Saturday in ISO week 38.
        #expect(FeatureTelemetry.installCohort(firstLaunch: utc(2026, 9, 19), calendar: utcISO) == "2026-W38")
        // ISO weeks straddle the calendar year: Jan 1 2027 (Friday) is
        // still 2026-W53, and Dec 29 2025 (Monday) is already 2026-W01.
        #expect(FeatureTelemetry.installCohort(firstLaunch: utc(2027, 1, 1), calendar: utcISO) == "2026-W53")
        #expect(FeatureTelemetry.installCohort(firstLaunch: utc(2025, 12, 29), calendar: utcISO) == "2026-W01")
    }

    /// Age counts calendar-day boundaries, not 24-hour spans, clamps at
    /// zero, and caps at the `365+` bucket.
    @Test func installAgeDays_uses_day_boundaries_clamps_and_caps() {
        let first = utc(2026, 9, 19, 23)
        func age(_ now: Date) -> String {
            FeatureTelemetry.installAgeDays(firstLaunch: first, now: now, calendar: utcISO)
        }

        // Same day → 0; one hour later across midnight → 1.
        #expect(age(utc(2026, 9, 19, 23)) == "0")
        #expect(age(utc(2026, 9, 20, 0)) == "1")
        #expect(age(utc(2026, 10, 19, 8)) == "30")
        // Clock went backwards → never negative.
        #expect(age(utc(2026, 9, 18)) == "0")
        // Cap.
        #expect(age(utc(2027, 9, 18)) == "364")
        #expect(age(utc(2027, 9, 19)) == "365+")
        #expect(age(utc(2030, 1, 1)) == "365+")
    }

    /// `daily_active` fires once per local calendar day with exactly the
    /// three retention dimensions, and is silent until the install is stamped.
    @Test func dailyActive_fires_once_per_day_with_install_dimensions() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }
        let (flags, flagCleanup) = makeFlagDefaults()
        defer { flagCleanup() }

        // Not stamped yet → silent (emitting bare would reopen a coverage gap).
        FeatureTelemetry.dailyActive(now: utc(2026, 9, 19), calendar: utcISO, service: service, defaults: flags)
        #expect(rec.events.isEmpty)

        flags.set(true, forKey: "hasCompletedOnboarding")
        FeatureTelemetry.stampFirstLaunchIfNeeded(
            now: utc(2026, 9, 19),
            birthDates: { [utc(2026, 2, 25)] },
            defaults: flags
        )

        // Three launches on the same day → one event.
        FeatureTelemetry.dailyActive(now: utc(2026, 9, 19, 9), calendar: utcISO, service: service, defaults: flags)
        FeatureTelemetry.dailyActive(now: utc(2026, 9, 19, 13), calendar: utcISO, service: service, defaults: flags)
        FeatureTelemetry.dailyActive(now: utc(2026, 9, 19, 23), calendar: utcISO, service: service, defaults: flags)
        #expect(rec.events.count == 1)
        #expect(rec.events[0].name == "daily_active")
        let props = business(rec.events[0].props)
        #expect(props.keys.sorted() == ["install_age_days", "install_cohort", "install_cohort_source"])
        #expect(props["install_cohort"] as? String == "2026-W09")
        #expect(props["install_age_days"] as? String == "206")
        #expect(props["install_cohort_source"] as? String == "inferred")

        // Next calendar day → fires again with the age advanced.
        FeatureTelemetry.dailyActive(now: utc(2026, 9, 20, 0), calendar: utcISO, service: service, defaults: flags)
        #expect(rec.events.count == 2)
        #expect(rec.events[1].props["install_age_days"] as? String == "207")
        #expect(rec.events[1].props["install_cohort"] as? String == "2026-W09")
    }

    /// `installProps` is what rides on `app_launched`: nil before the stamp,
    /// the same three dimensions afterwards.
    @Test func installProps_nil_before_stamp_then_carries_dimensions() {
        let (flags, flagCleanup) = makeFlagDefaults()
        defer { flagCleanup() }

        #expect(FeatureTelemetry.installProps(now: utc(2026, 9, 19), calendar: utcISO, defaults: flags) == nil)

        FeatureTelemetry.stampFirstLaunchIfNeeded(now: utc(2026, 9, 19), birthDates: { [] }, defaults: flags)
        let props = FeatureTelemetry.installProps(now: utc(2026, 9, 21), calendar: utcISO, defaults: flags)!
            .mapValues { $0 as Any }
        #expect(props.keys.sorted() == ["install_age_days", "install_cohort", "install_cohort_source"])
        #expect(props["install_cohort"] as? String == "2026-W38")
        #expect(props["install_age_days"] as? String == "2")
        #expect(props["install_cohort_source"] as? String == "install")
    }

    /// `app_launched` carries whatever launch props the caller resolved,
    /// plus the global RAM bucket — and nothing else.
    @Test func appLaunched_carries_install_dimensions() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }
        let (flags, flagCleanup) = makeFlagDefaults()
        defer { flagCleanup() }

        FeatureTelemetry.stampFirstLaunchIfNeeded(now: utc(2026, 9, 19), birthDates: { [] }, defaults: flags)
        let props = FeatureTelemetry.installProps(now: utc(2026, 9, 19), calendar: utcISO, defaults: flags)!
        // `configure()` needs a real key; `track` is the path it takes.
        service.track("app_launched", props)

        #expect(rec.events.count == 1)
        #expect(rec.events[0].name == "app_launched")
        let sent = business(rec.events[0].props)
        #expect(sent.keys.sorted() == ["install_age_days", "install_cohort", "install_cohort_source"])
        #expect(sent["install_cohort"] as? String == "2026-W38")
        #expect(sent["install_age_days"] as? String == "0")
        #expect(sent["install_cohort_source"] as? String == "install")
    }

    /// Retention events obey the same consent gate as everything else.
    @Test func dailyActive_drops_when_consent_declined() {
        let suiteName = "feature-telemetry-daily-declined-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = Recorder()
        let service = TelemetryService(
            defaults: defaults,
            emit: { name, props in
                recorder.events.append(Event(name: name, props: props.mapValues { $0 as Any }))
            }
        )
        service.markStartedForTesting()
        service.setEnabled(false)  // declined → drop

        FeatureTelemetry.stampFirstLaunchIfNeeded(now: utc(2026, 9, 19), birthDates: { [] }, defaults: defaults)
        FeatureTelemetry.dailyActive(now: utc(2026, 9, 19), calendar: utcISO, service: service, defaults: defaults)

        #expect(recorder.events.isEmpty)
    }

    // MARK: - Hardware RAM bucket (attached to every event)

    /// Every emitted event must carry the coarse `total_memory_gb` bucket so
    /// dashboards can segment any metric (bounce, funnel, adoption) by machine
    /// class. The value is a known whole-GB tier label or the `"128+"` cap.
    @Test func everyEvent_carries_total_memory_gb_bucket() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.serverStarted(service: service)

        #expect(rec.events.count == 1)
        let bucket = rec.events[0].props["total_memory_gb"] as? String
        #expect(bucket != nil)
        let allowed: Set<String> = ["8", "16", "18", "24", "32", "36", "48", "64", "96", "128", "128+"]
        #expect(allowed.contains(bucket ?? ""))
    }

    @Test func everyEvent_carries_closed_build_channel() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.serverStarted(service: service)

        let channel = rec.events[0].props["build_channel"] as? String
        #expect(TelemetryService.buildChannels.contains(channel ?? ""))
    }

    @Test func buildChannel_separatesShippedProofAndDevBuilds() {
        let shipped = "/Applications/Osaurus.app"
        #expect(TelemetryService.buildChannel(bundleID: "com.dinoki.osaurus", bundlePath: shipped, isDebug: false) == "release")
        #expect(TelemetryService.buildChannel(bundleID: "com.dinoki.osaurus", bundlePath: shipped, isDebug: true) == "debug")
        #expect(
            TelemetryService.buildChannel(
                bundleID: "com.dinoki.osaurus.sandboxpodproof", bundlePath: "/tmp/proof/Osaurus.app", isDebug: false)
                == "proof")
        #expect(
            TelemetryService.buildChannel(
                bundleID: "com.dinoki.osaurus",
                bundlePath: "/Users/x/Library/Developer/Xcode/DerivedData/osaurus-abc/Build/Products/Release/osaurus.app",
                isDebug: false) == "dev")
        #expect(TelemetryService.buildChannel(bundleID: nil, bundlePath: "/repo/.build/debug", isDebug: false) == "dev")
        #expect(TelemetryService.buildChannel(bundleID: "com.example.fork", bundlePath: shipped, isDebug: false) == "dev")
        #expect(
            TelemetryService.buildChannel(
                bundleID: "com.dinoki.osaurus.beta", bundlePath: "/Applications/Osaurus Beta.app", isDebug: false)
                == "beta")
    }

    @Test func sandboxBoot_emitsClosedDominantPhase() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        let sample = SandboxBootSample(
            kind: .cold, startedAt: Date(), assetResolution: 40, containerCreate: 90,
            vmBoot: 2, configure: 1, totalToRunning: 133)
        #expect(sample.dominantPhase == "create")
        FeatureTelemetry.sandboxBoot(
            kind: sample.kind.rawValue, durationBucket: "60-300s", dominantPhase: sample.dominantPhase, service: service)

        let props = business(rec.events[0].props)
        #expect(Set(props.keys) == ["kind", "duration_bucket", "dominant_phase"])
        #expect(props["dominant_phase"] as? String == "create")
        let unmeasured = SandboxBootSample(
            kind: .warm, startedAt: Date(), assetResolution: nil, containerCreate: nil,
            vmBoot: nil, configure: nil, totalToRunning: 1)
        #expect(unmeasured.dominantPhase == "unknown")
        #expect(SandboxBootSample.dominantPhases.contains(unmeasured.dominantPhase))
    }

    @Test func sandboxProvisionFailure_attachesOwnerStateAndBootstrapStepOnlyWhenKnown() {
        let (service, rec, cleanup) = makeRecordingService()
        defer { cleanup() }

        FeatureTelemetry.sandboxProvisionFailure(
            category: "vmnet_in_use", backend: "vm", phase: "vm_ownership", errorClass: "sandbox_ownership_conflict",
            trigger: "launch_autostart", coldStart: false, ownerState: "osaurus_alive", service: service)
        FeatureTelemetry.sandboxProvisionFailure(
            category: "agent_provision_failed", backend: "vm", phase: "agent_provision.bootstrap_script",
            errorClass: "sandbox_user_creation_failed", trigger: "agent_switch", coldStart: false,
            bootstrapStep: "adduser", service: service)

        let conflict = business(rec.events[0].props)
        #expect(conflict["owner_state"] as? String == "osaurus_alive")
        #expect(conflict["bootstrap_step"] == nil)
        let script = business(rec.events[1].props)
        #expect(script["bootstrap_step"] as? String == "adduser")
        #expect(script["owner_state"] == nil)
    }
}
