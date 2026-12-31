//
//  ModelOptions.swift
//  osaurus
//
//  Registry-based model options system. Each ModelProfile declares the options
//  a family of models supports; the UI renders them dynamically and the values
//  flow through to the request builder.
//

import Foundation
import os

// MARK: - Option Value

enum ModelOptionValue: Sendable, Equatable, Hashable, Codable {
    case string(String)
    case bool(Bool)
    case int(Int)
    case double(Double)

    var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }
}

// MARK: - Option Definition

struct ModelOptionSegment: Identifiable, Sendable {
    /// A segment that clears the explicit choice. Its row already offers
    /// what "Reset to default" would, so the picker shows no reset link.
    static let defaultID = "default"

    let id: String
    let label: String
}

struct ModelOptionDefinition: Identifiable, Sendable {
    enum Kind: Sendable {
        case segmented([ModelOptionSegment])
        case toggle(default: Bool)
    }

    let id: String
    let label: String
    let icon: String?
    let kind: Kind
    /// What the option does, shown behind an info icon beside its heading.
    /// Nil for rows the label fully describes.
    let help: String?
    /// State the user must see without hovering (e.g. the option is blocked
    /// for this bundle). Rendered as a footnote under the rows.
    let notice: String?

    init(id: String, label: String, icon: String? = nil, kind: Kind, help: String? = nil, notice: String? = nil) {
        self.id = id
        self.label = label
        self.icon = icon
        self.kind = kind
        self.help = help
        self.notice = notice
    }
}

// MARK: - Remote Reasoning Capabilities (catalog-driven)

/// Ordered reasoning-effort capability set for a remote model, sourced from a
/// live provider catalog (the ChatGPT/Codex `/models` response) or a
/// documented API contract (official OpenAI GPT-5.6). Level ids are exact
/// wire values (`low`, `xhigh`, `ultra`, ...); only presentation labels are
/// mapped locally, so the original id always passes through unchanged.
struct ModelReasoningCapabilities: Sendable, Equatable, Hashable {
    struct Level: Sendable, Equatable, Hashable, Identifiable {
        /// Wire effort id, e.g. "xhigh".
        let id: String
        /// Catalog-provided copy for the level (secondary text in the picker).
        let description: String?

        init(id: String, description: String? = nil) {
            self.id = id
            self.description = description
        }
    }

    /// Supported levels in catalog order.
    let levels: [Level]
    /// Catalog default effort id. Display-only: shown when the user made no
    /// explicit choice, never synthesized into requests.
    let defaultLevelId: String?

    var isEmpty: Bool { levels.isEmpty }

    /// Human label for a wire effort id, matching ChatGPT's own naming.
    /// Unknown ids fall back to a capitalized form so a new catalog level
    /// still renders sensibly before Osaurus learns its label.
    static func displayLabel(forEffort effort: String) -> String {
        switch effort.lowercased() {
        case "none": return L("None")
        case "off", "no_think", "no-think": return L("Off")
        case "minimal": return L("Minimal")
        case "low": return L("Light")
        case "medium": return L("Medium")
        case "high": return L("High")
        case "xhigh": return L("Extra High")
        case "max": return L("Max")
        case "ultra": return L("Ultra")
        default: return effort.capitalized
        }
    }

    /// The dynamic `reasoningEffort` option definition for this capability
    /// set, used by both the option normalizer (segment validation) and the
    /// UI (segment rendering).
    var reasoningOptionDefinition: ModelOptionDefinition {
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Effort"),
            icon: "brain",
            kind: .segmented(
                levels.map { ModelOptionSegment(id: $0.id, label: Self.displayLabel(forEffort: $0.id)) }
            )
        )
    }

    /// Documented reasoning contract for GPT-5.6 (Sol/Terra/Luna) on the
    /// official `api.openai.com` API-key route: `none` through `max`,
    /// defaulting to `medium`. The public API does NOT expose Codex's
    /// `ultra`; this profile must never grow it, and it applies only to the
    /// official host — custom OpenAI-compatible providers keep the generic
    /// fallback behavior.
    static let officialOpenAIGPT56 = ModelReasoningCapabilities(
        levels: ["none", "low", "medium", "high", "xhigh", "max"].map { Level(id: $0) },
        defaultLevelId: "medium"
    )

    /// Documented reasoning contract for GPT-6 Astra (`gpt-6-astra`) on the
    /// official `api.openai.com` API-key route: `low` through `max`,
    /// defaulting to `medium`. Unlike GPT-5.6, Astra does NOT accept `none`
    /// (developers.openai.com/api/docs/models/gpt-6-astra, audited 2026-09);
    /// offering it would 400 the request. Same host scoping as the 5.6
    /// profile — never applied to custom OpenAI-compatible providers.
    static let officialOpenAIGPT6Astra = ModelReasoningCapabilities(
        levels: ["low", "medium", "high", "xhigh", "max"].map { Level(id: $0) },
        defaultLevelId: "medium"
    )

    /// Documented contract for the GPT-6 models that do accept `none`
    /// (`gpt-6.1-terra`, `gpt-6-luna`, `gpt-6-sol`): `none` through `max`, defaulting to
    /// `medium`. Same official-host scoping as the Astra profile.
    static let officialOpenAIGPT6WithNone = ModelReasoningCapabilities(
        levels: ["none", "low", "medium", "high", "xhigh", "max"].map { Level(id: $0) },
        defaultLevelId: "medium"
    )

    init(levels: [Level], defaultLevelId: String?) {
        self.levels = levels
        self.defaultLevelId = defaultLevelId
    }

    /// Build from live Codex catalog metadata; nil when the catalog exposes
    /// no reasoning levels for the model (older slugs keep the generic
    /// static profile).
    init?(codex metadata: CodexModelMetadata) {
        let levels = metadata.supportedReasoningLevels.map {
            Level(id: $0.effort, description: $0.description)
        }
        guard !levels.isEmpty else { return nil }
        self.init(levels: levels, defaultLevelId: metadata.defaultReasoningLevel)
    }
}

/// Process-global dynamic reasoning capability catalog, keyed by the FULL
/// provider-prefixed model id (e.g. "openai-chatgpt/gpt-5.6-terra") so the
/// same slug offered by two routes (Codex OAuth vs official API key) never
/// receives the wrong provider's effort set.
///
/// Lock-backed because `ChatEngine` re-normalizes request options off the
/// SwiftUI layer; without a globally readable resolver, valid `xhigh`/`max`/
/// `ultra` selections would be dropped by the static four-tier profile.
/// `ModelPickerItemCache` atomically replaces the whole catalog on every
/// rebuild, which also clears entries for removed/disconnected providers.
enum RemoteReasoningCapabilityCatalog {
    private struct State {
        var capabilities: [String: ModelReasoningCapabilities] = [:]
        /// Models whose route publishes its own reasoning contract (the Osaurus
        /// Router). Name-matched static profiles never apply to them: no entry
        /// in `capabilities` means the route takes no reasoning control.
        var authoritative: Set<String> = []
    }

    private static let box = OSAllocatedUnfairLock<State>(initialState: State())

    static func replaceAll(
        _ capabilities: [String: ModelReasoningCapabilities],
        authoritative: Set<String> = []
    ) {
        box.withLock { $0 = State(capabilities: capabilities, authoritative: authoritative) }
    }

    static func capabilities(for modelId: String) -> ModelReasoningCapabilities? {
        box.withLock { $0.capabilities[modelId] }
    }

    static func isAuthoritative(_ modelId: String) -> Bool {
        box.withLock { $0.authoritative.contains(modelId) }
    }

    /// Current contents, for save/restore around tests.
    static func snapshot() -> [String: ModelReasoningCapabilities] {
        box.withLock { $0.capabilities }
    }
}

// MARK: - Model Profile Protocol

protocol ModelProfile: Sendable {
    static func matches(modelId: String) -> Bool
    static var displayName: String { get }
    static var options: [ModelOptionDefinition] { get }
    static var defaults: [String: ModelOptionValue] { get }

    /// Mapping for a dedicated "Thinking/Reasoning" toggle in the input area.
    /// Returns the option ID (like "disableThinking") and whether the stored
    /// boolean is inverted (`true` means disabled, so the UI shows OFF).
    static var thinkingOption: (id: String, inverted: Bool)? { get }
}

extension ModelProfile {
    static var thinkingOption: (id: String, inverted: Bool)? { nil }
}

// MARK: - Registry

enum ModelProfileRegistry {
    static let profiles: [any ModelProfile.Type] = [
        VeniceModelProfile.self,
        // Version-specific OpenAI profiles must precede the generic
        // `OpenAIReasoningProfile` fallback: first match wins.
        OpenAIOSeriesReasoningProfile.self,
        OpenAIGPT51ReasoningProfile.self,
        OpenAIGPT52PlusReasoningProfile.self,
        OpenAIGPT6ReasoningProfile.self,
        OpenAIReasoningProfile.self,
        MistralReasoningProfile.self,
        ZaiGlmReasoningProfile.self,
        QwenThinkingProfile.self,
        MiniCPMOThinkingProfile.self,
        NemotronThinkingProfile.self,
        LagunaThinkingProfile.self,
        // DeepSeek-V4.1 names also match the broader DSV4 matcher; first match wins.
        DSV41ReasoningProfile.self,
        DSV4ReasoningProfile.self,
        Hy4ReasoningProfile.self,
        Hy3ReasoningProfile.self,
        LingRuntimeProfile.self,
        ZayaThinkingProfile.self,
        Gemma4RuntimeProfile.self,
        MuseGlimmerReasoningProfile.self,
    ] + GeminiImageModels.profiles

    /// Memoized `profile(for:)` results, keyed by model id.
    ///
    /// The lookup walks every registered profile and calls `matches`, and
    /// those matchers lowercase the id and run family regexes. SwiftUI reads
    /// this from composer and picker body getters on every evaluation, so the
    /// scan showed up on the main thread in hang samples. Only the name-only
    /// profiles above are stable for the life of the process. AutoThinkingProfile
    /// depends on asynchronous, invalidatable bundle discovery and must NEVER
    /// be memoized here (including its provisional cold miss).
    private static let profileMemoLock = NSLock()
    private nonisolated(unsafe) static var profileMemo: [String: (any ModelProfile.Type)?] = [:]

    static func profile(for modelId: String) -> (any ModelProfile.Type)? {
        if RemoteReasoningCapabilityCatalog.isAuthoritative(modelId) { return nil }
        profileMemoLock.lock()
        let cached = profileMemo[modelId]
        profileMemoLock.unlock()
        let named: (any ModelProfile.Type)?
        if let cached {
            named = cached
        } else {
            named = profiles.first { $0.matches(modelId: modelId) }
            profileMemoLock.lock()
            profileMemo.updateValue(named, forKey: modelId)
            profileMemoLock.unlock()
        }
        if let named { return named }
        return AutoThinkingProfile.matches(modelId: modelId) ? AutoThinkingProfile.self : nil
    }

    static func defaults(for modelId: String) -> [String: ModelOptionValue] {
        profile(for: modelId)?.defaults ?? [:]
    }

    /// Catalog-driven reasoning capabilities for a (full, provider-prefixed)
    /// model id, when a connected provider published them. Local bundles get
    /// the same treatment from their stamped effort contract
    /// (`jang_config.reasoning.supported_reasoning_efforts`, with a
    /// template-derived fallback for raw HF bundles): Qwen3.8 accepts ONLY
    /// low/medium/xhigh and its template raises on anything else, so the
    /// picker must offer exactly the declared set rather than the generic
    /// ladder.
    static func reasoningCapabilities(for modelId: String) -> ModelReasoningCapabilities? {
        if let remote = RemoteReasoningCapabilityCatalog.capabilities(for: modelId) {
            return remote
        }
        if RemoteReasoningCapabilityCatalog.isAuthoritative(modelId) { return nil }
        return DeclaredReasoningEffort.capabilities(forModelId: modelId)
    }

    /// The effort id the UI should display as active: the explicit persisted
    /// choice when present, otherwise the catalog default. Display-only —
    /// the default is never synthesized into `modelOptions`/requests, so the
    /// backend still applies it naturally.
    static func effectiveReasoningEffort(
        for modelId: String,
        values: [String: ModelOptionValue]
    ) -> String? {
        if let explicit = normalizedOptions(for: modelId, persisted: values)["reasoningEffort"]?.stringValue {
            return explicit
        }
        return reasoningCapabilities(for: modelId)?.defaultLevelId
    }

    /// Display label for the model chip's inline reasoning suffix
    /// ("Terra · Extra High", "deepseek-v4 · Instruct"): the effective
    /// effort's presentation label from the model's segmented reasoning
    /// option — dynamic catalog first (ChatGPT-style labels), then the
    /// static profile's own segment labels. Nil when the model has no
    /// segmented `reasoningEffort` option or no effective value to show.
    static func inlineReasoningSuffixLabel(
        for modelId: String,
        values: [String: ModelOptionValue]
    ) -> String? {
        if let capabilities = reasoningCapabilities(for: modelId), !capabilities.isEmpty {
            let effective =
                effectiveReasoningEffort(for: modelId, values: values) ?? capabilities.defaultLevelId
            return effective.map { ModelReasoningCapabilities.displayLabel(forEffort: $0) }
        }
        guard
            let option = profile(for: modelId)?.options
                .first(where: { $0.id == "reasoningEffort" }),
            case .segmented(let segments) = option.kind
        else { return nil }
        let effective =
            values["reasoningEffort"]?.stringValue
            ?? defaults(for: modelId)["reasoningEffort"]?.stringValue
        guard let effective else { return nil }
        return segments.first(where: { $0.id == effective })?.label
            ?? ModelReasoningCapabilities.displayLabel(forEffort: effective)
    }

    static func options(for modelId: String) -> [ModelOptionDefinition] {
        // Provider-scoped live capabilities win over the static profiles:
        // the catalog is authoritative for which efforts a model accepts
        // (Terra offers `ultra`, Luna stops at `max`). Static profiles remain
        // the fallback for older models and pre-catalog states.
        if let capabilities = reasoningCapabilities(for: modelId), !capabilities.isEmpty {
            return [capabilities.reasoningOptionDefinition]
        }
        return profile(for: modelId)?.options ?? []
    }

    static func normalizedOptions(
        for modelId: String,
        persisted: [String: ModelOptionValue]?
    ) -> [String: ModelOptionValue] {
        let definitions = options(for: modelId)
        guard !definitions.isEmpty else { return [:] }

        // Do not synthesize profile defaults into requests. Missing values mean
        // "let the model bundle/runtime decide"; only explicit UI/API choices
        // are allowed to reach modelOptions.
        guard var persisted else { return [:] }

        let allowedIds = Set(definitions.map(\.id))
        // Segment ids allowed per option. A persisted segment value that is no
        // longer offered (e.g. an old Mistral `reasoningEffort: "medium"` after
        // the option set was narrowed to none/high) must be dropped, not sent to
        // the wire, where it would be rejected.
        let allowedSegmentValues: [String: Set<String>] = definitions.reduce(into: [:]) { acc, def in
            if case .segmented(let segments) = def.kind {
                acc[def.id] = Set(segments.map(\.id))
            }
        }
        // A bundle can declare native low as its Off rail. Preserve old saved
        // selections when discovery replaces the native effort list with modes.
        if let effort = persisted["reasoningEffort"]?.stringValue,
            let mode = DeclaredReasoningEffort.mode(
                forNativeEffort: effort, control: DeclaredReasoningEffort.control(forModelId: modelId)),
            allowedSegmentValues["reasoningEffort"]?.contains(mode) == true
        {
            persisted["reasoningEffort"] = .string(mode)
        }
        // An explicit Off from the older toggle remains Off when asynchronous
        // bundle discovery replaces it with an effort picker. Do not convert
        // an absent choice into a default or invent an unsupported direct rail.
        // The boolean took precedence in the adapter when both keys existed;
        // retain that intent while migrating to the single offered control.
        if !allowedIds.contains("disableThinking"),
            persisted["disableThinking"]?.boolValue == true,
            allowedSegmentValues["reasoningEffort"]?.contains("none") == true
        {
            persisted["reasoningEffort"] = .string("none")
        }
        return persisted.filter { key, value in
            guard allowedIds.contains(key) else { return false }
            guard let segments = allowedSegmentValues[key] else { return true }
            guard let stringValue = value.stringValue else { return true }
            return segments.contains(stringValue)
        }
    }

    static func boolOptionValue(
        for modelId: String,
        optionId: String,
        values: [String: ModelOptionValue]
    ) -> Bool? {
        values[optionId]?.boolValue
    }

    static func thinkingEnabled(
        for modelId: String,
        values: [String: ModelOptionValue]
    ) -> Bool? {
        guard let option = profile(for: modelId)?.thinkingOption,
            let value = boolOptionValue(for: modelId, optionId: option.id, values: values)
        else {
            return nil
        }
        return option.inverted ? !value : value
    }

    /// The stored option id/value pair for a semantic "thinking enabled"
    /// choice. This is the single conversion point between the UI's semantic
    /// on/off state and the profile-specific stored boolean, so inverted
    /// options like `disableThinking` cannot flip the wrong way at a call
    /// site. Nil when the model has no thinking toggle.
    static func thinkingStoredOption(
        for modelId: String,
        enabled: Bool
    ) -> (id: String, value: ModelOptionValue)? {
        guard let option = profile(for: modelId)?.thinkingOption else { return nil }
        return (option.id, .bool(option.inverted ? !enabled : enabled))
    }

    /// The stored option that turns reasoning OFF for a background request
    /// (titles, follow-ups, session state, judges): the profile's thinking
    /// toggle when it has one, else the bundle's declared off rail on its
    /// `reasoning_effort` ladder (e.g. Inkling-2-Mini's `effort_map` `none`
    /// level, Nemotron-style `reasoning_modes` off). Without this a
    /// ladder-only model ran every housekeeping call at its default (high)
    /// effort, spending most of its budget thinking. Nil when the model
    /// declares no way to turn reasoning off — nothing is invented.
    static func thinkingOffStoredOption(
        for modelId: String
    ) -> (id: String, value: ModelOptionValue)? {
        if let toggle = thinkingStoredOption(for: modelId, enabled: false) { return toggle }
        switch DeclaredReasoningEffort.control(forModelId: modelId) {
        case .modeKwargs(_, _, let kwargs)? where kwargs["none"] != nil:
            return ("reasoningEffort", .string("none"))
        case .levels(let levels, _)?:
            guard let off = levels.first(where: { DeclaredReasoningEffort.isOffEffort($0) }) else {
                return nil
            }
            return ("reasoningEffort", .string(off))
        default:
            return nil
        }
    }

    /// The reasoning state the Thinking control (picker row + model-chip
    /// suffix) should show when the user has made no explicit choice.
    /// Requests intentionally send nothing in that case (see
    /// `normalizedOptions`), so the engine runs the model's chat-template
    /// default — ornith / qwen3.5 default thinking-ON, gemma-4 defaults OFF.
    /// Reporting that here keeps the control honest instead of the old
    /// hardcoded "off" that lied for default-on models. Reads the local bundle's template
    /// via `LocalReasoningCapability`, so it is a view-layer helper (potential
    /// disk touch) rather than part of the pure registry lookups above.
    static func thinkingDefaultOn(for modelId: String) -> Bool {
        LocalReasoningCapability.capability(forModelId: modelId).defaultThinkingOn
    }
}

// MARK: - DSV4 Reasoning Profile

/// DeepSeek-V4 / DSV4 Flash JANG bundles use vmlx's dedicated DSV4 encoder
/// rather than a generic `enable_thinking`-only Jinja path. For DSV4-0731 the
/// runtime has four intentional modes:
/// - instruct: compatibility id for the direct/off rail (`enable_thinking=false`)
/// - low/high/max: exact 0731 reasoning-effort values passed through to vmlx
///
/// DeepSeek-V4.1 names match ``DSV41ReasoningProfile`` first (registered
/// ahead of this profile), which offers V4.1's full effort ladder.
///
/// The bundle default is low. The default below is display-only; Osaurus does
/// not synthesize it into requests, so bundle metadata remains authoritative.
struct DSV4ReasoningProfile: ModelProfile {
    static let displayName = "DSV4 Reasoning"

    static func matches(modelId: String) -> Bool {
        ModelFamilyNames.isDSV4Family(modelId)
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Mode"),
            icon: "brain.head.profile",
            kind: .segmented([
                ModelOptionSegment(id: "instruct", label: L("Off")),
                ModelOptionSegment(id: "low", label: L("Low")),
                ModelOptionSegment(id: "high", label: L("High")),
                ModelOptionSegment(id: "max", label: L("Max")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("low")
    ]

    static func normalizedEffort(_ value: String) -> String? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "instruct", "chat", "none", "no_think", "off", "disabled", "false":
            return "instruct"
        case "low", "high", "max":
            return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        default:
            return nil
        }
    }
}

/// DeepSeek-V4.1 bundles (`model_type=deepseek_v41`) render a numeric
/// `Reasoning Effort: N` line, and vmlx's encoder
/// (`DeepseekV4ChatEncoder.reasoningBudget`) maps the named ladder onto it:
/// low 50, medium 62, high 75, xhigh 88, max 100 (`minimal` 25). Off is the
/// direct chat rail (`enable_thinking=false`, no effort line), stored as
/// `instruct` like DSV4-0731 so saved choices keep working; `none` and the
/// other off aliases normalize to it. The V4.1 default budget is 50 (low);
/// the default below is display-only and never synthesized into requests.
struct DSV41ReasoningProfile: ModelProfile {
    static let displayName = "DeepSeek-V4.1 Reasoning"

    static func matches(modelId: String) -> Bool {
        ModelFamilyNames.isDSV41Family(modelId)
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Mode"),
            icon: "brain.head.profile",
            kind: .segmented([
                ModelOptionSegment(id: "instruct", label: L("Off")),
                ModelOptionSegment(id: "low", label: L("Low")),
                ModelOptionSegment(id: "medium", label: L("Medium")),
                ModelOptionSegment(id: "high", label: L("High")),
                ModelOptionSegment(id: "xhigh", label: L("Extra High")),
                ModelOptionSegment(id: "max", label: L("Max")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("low")
    ]

    /// The V4.1 named efforts, plus the shared off aliases mapped to
    /// `instruct`. Nil for anything else (numeric budgets, `minimal`), which
    /// the adapter forwards unchanged for vmlx's encoder to resolve.
    static func normalizedEffort(_ value: String) -> String? {
        let lowered = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "low", "medium", "high", "xhigh", "max":
            return lowered
        default:
            return DSV4ReasoningProfile.normalizedEffort(lowered) == "instruct" ? "instruct" : nil
        }
    }
}

/// Muse Glimmer: reasoning is a system-prompt sentence
/// (`Reasoning strength: <value>`), not a thinking toggle, and the model's
/// level set is four — low / medium / high / xhigh — with `xhigh` the tier
/// intended for coding and agentic work. There is no "off": the template
/// always renders a strength line, so the lowest the UI can honestly offer
/// is `low`. Default mirrors the template's own fallback (`high`) so the
/// chip shows what actually happens when the user has chosen nothing.
struct MuseGlimmerReasoningProfile: ModelProfile {
    static let displayName = "Muse Glimmer Reasoning"

    static func matches(modelId: String) -> Bool {
        ModelFamilyNames.isMuseGlimmerFamily(modelId)
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Strength"),
            icon: "brain.head.profile",
            kind: .segmented([
                ModelOptionSegment(id: "low", label: L("Low")),
                ModelOptionSegment(id: "medium", label: L("Medium")),
                ModelOptionSegment(id: "high", label: L("High")),
                ModelOptionSegment(id: "xhigh", label: L("Extra High")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("high")
    ]
}

// MARK: - OpenAI Reasoning Profiles

/// Shared helpers for the OpenAI static profiles. The documented
/// `reasoning_effort` contract is version-specific (audited against the
/// OpenAI reasoning guide + Azure compatibility matrix, 2026-07):
/// - o1/o3/o4: `low`/`medium`/`high` only — `minimal` and `none` are
///   rejected.
/// - Original gpt-5 family (gpt-5, -mini, -nano, -codex): `minimal` through
///   `high`; no `none`. (`gpt-5-pro` accepts only `high`; not modeled
///   separately — the picker still offers the shared set for it.)
/// - gpt-5.1: replaces `minimal` with `none`; no `xhigh`.
/// - gpt-5.2 through gpt-5.5: `none` through `xhigh`.
/// - gpt-5.6: `none` through `max` — carried by the documented public
///   capability profile on the official route (`ModelReasoningCapabilities
///   .officialOpenAIGPT56`) and the live Codex catalog; on custom
///   OpenAI-compatible hosts it falls through to the 5.2+ static set, which
///   is never assumed to include `max`.
/// - gpt-6: Astra and 6.1 Sol `low` through `max`, no `none`
///   (`officialOpenAIGPT6Astra`); 6 Sol, Terra and Luna `none` through `max`
///   (`officialOpenAIGPT6WithNone`). Both are official-route profiles beside
///   the live Codex catalog; the static `OpenAIGPT6ReasoningProfile` offers
///   `low` through `xhigh` on custom hosts.
private enum OpenAIModelVersion {
    static func bare(_ modelId: String) -> String {
        modelId.lowercased().split(separator: "/").last.map(String.init)
            ?? modelId.lowercased()
    }

    /// Whether the id names a GPT-6 family model (`gpt-6-astra`, dated
    /// snapshots, future `gpt-6.x` minors).
    static func isGPT6(_ modelId: String) -> Bool {
        let bare = Self.bare(modelId)
        guard bare.hasPrefix("gpt-6") else { return false }
        // Reject fused suffixes like a hypothetical "gpt-60"; accept the
        // bare family, a dash codename, or a dotted minor.
        let rest = bare.dropFirst("gpt-6".count)
        return rest.isEmpty || rest.hasPrefix("-") || rest.hasPrefix(".")
    }

    /// The minor version N for a "gpt-5.N…" id; nil for the original gpt-5
    /// family and non-gpt-5 ids.
    static func gpt5Minor(_ modelId: String) -> Int? {
        let bare = Self.bare(modelId)
        guard bare.hasPrefix("gpt-5.") else { return nil }
        let digits = bare.dropFirst("gpt-5.".count).prefix(while: \.isNumber)
        return Int(digits)
    }
}

/// OpenAI o-series reasoning models (o1/o3/o4, including -mini/-pro
/// variants) — `low`/`medium`/`high` only. `minimal` is rejected by the
/// API for these ids.
struct OpenAIOSeriesReasoningProfile: ModelProfile {
    static let displayName = "Reasoning"

    static func matches(modelId: String) -> Bool {
        let bare = OpenAIModelVersion.bare(modelId)
        return ["o1", "o3", "o4"].contains { bare.hasPrefix($0) }
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Effort"),
            icon: "brain",
            kind: .segmented([
                ModelOptionSegment(id: "low", label: L("Low")),
                ModelOptionSegment(id: "medium", label: L("Medium")),
                ModelOptionSegment(id: "high", label: L("High")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("medium")
    ]
}

/// GPT-5.1 — `none`/`low`/`medium`/`high`. 5.1 dropped `minimal` in favor
/// of `none` and does not accept `xhigh` (only the codex-max slug did).
/// The API default is `none`.
struct OpenAIGPT51ReasoningProfile: ModelProfile {
    static let displayName = "Reasoning"

    static func matches(modelId: String) -> Bool {
        OpenAIModelVersion.gpt5Minor(modelId) == 1
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Effort"),
            icon: "brain",
            kind: .segmented([
                ModelOptionSegment(id: "none", label: L("None")),
                ModelOptionSegment(id: "low", label: L("Low")),
                ModelOptionSegment(id: "medium", label: L("Medium")),
                ModelOptionSegment(id: "high", label: L("High")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("none")
    ]
}

/// GPT-5.2 and later minors (5.2–5.5, and 5.6+ on custom hosts where the
/// documented public capability profile doesn't apply) — `none` through
/// `xhigh`, defaulting to `medium`. `max` is never offered statically; it
/// requires the documented 5.6 public profile or live Codex catalog.
struct OpenAIGPT52PlusReasoningProfile: ModelProfile {
    static let displayName = "Reasoning"

    static func matches(modelId: String) -> Bool {
        guard let minor = OpenAIModelVersion.gpt5Minor(modelId) else { return false }
        return minor >= 2
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Effort"),
            icon: "brain",
            kind: .segmented([
                ModelOptionSegment(id: "none", label: L("None")),
                ModelOptionSegment(id: "low", label: L("Low")),
                ModelOptionSegment(id: "medium", label: L("Medium")),
                ModelOptionSegment(id: "high", label: L("High")),
                ModelOptionSegment(id: "xhigh", label: L("Extra High")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("medium")
    ]
}

/// GPT-6 family (Astra) on hosts without a documented/live capability
/// profile — `low` through `xhigh`, defaulting to `medium`. Astra rejects
/// `none` outright, so it is not offered; `max` is never offered statically
/// (same policy as 5.6: it requires the documented official-route profile or
/// the live Codex catalog).
struct OpenAIGPT6ReasoningProfile: ModelProfile {
    static let displayName = "Reasoning"

    static func matches(modelId: String) -> Bool {
        OpenAIModelVersion.isGPT6(modelId)
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Effort"),
            icon: "brain",
            kind: .segmented([
                ModelOptionSegment(id: "low", label: L("Low")),
                ModelOptionSegment(id: "medium", label: L("Medium")),
                ModelOptionSegment(id: "high", label: L("High")),
                ModelOptionSegment(id: "xhigh", label: L("Extra High")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("medium")
    ]
}

/// Generic OpenAI reasoning fallback. Registered after the version-specific
/// profiles above, so in practice it resolves only for the original gpt-5
/// family (gpt-5, -mini, -nano, -codex), which accepts `minimal` through
/// `high`. Its broad `matches` (any o1/o3/o4/gpt-5*/gpt-6* id) is
/// intentionally kept: `RemoteProviderService` uses it as the "OpenAI
/// reasoning model" wire predicate (max_completion_tokens, temperature/top_p
/// stripping) — GPT-6 Astra rejects `temperature`/`top_p` like the rest.
struct OpenAIReasoningProfile: ModelProfile {
    static let displayName = "Reasoning"

    private static let reasoningModelPrefixes = ["o1", "o3", "o4", "gpt-5"]

    static func matches(modelId: String) -> Bool {
        let bare = OpenAIModelVersion.bare(modelId)
        return reasoningModelPrefixes.contains { bare.hasPrefix($0) }
            || OpenAIModelVersion.isGPT6(modelId)
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Effort"),
            icon: "brain",
            kind: .segmented([
                ModelOptionSegment(id: "minimal", label: L("Minimal")),
                ModelOptionSegment(id: "low", label: L("Low")),
                ModelOptionSegment(id: "medium", label: L("Medium")),
                ModelOptionSegment(id: "high", label: L("High")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("medium")
    ]
}

// MARK: - Mistral Reasoning Profile

/// Mistral's adjustable-reasoning models — supports reasoning effort control
/// via the `reasoning_effort` request field. Per Mistral's reasoning docs
/// (audited 2026-07), adjustable reasoning exists ONLY on `mistral-small-*`
/// and `mistral-medium-3-5`/`3.5`; plain `mistral-medium-latest`,
/// `mistral-large-*`, and the always-reasoning `magistral-*` family all
/// reject the parameter with HTTP 400, so the match must not widen to the
/// whole `mistral-medium` prefix.
struct MistralReasoningProfile: ModelProfile {
    static let displayName = "Reasoning Effort"

    static func matches(modelId: String) -> Bool {
        let bare =
            modelId.lowercased().split(separator: "/").last.map(String.init)
            ?? modelId.lowercased()
        return bare.hasPrefix("mistral-small") || bare.hasPrefix("mistral-medium-3")
    }

    // Mistral's chat-completions `reasoning_effort` accepts only `none` and
    // `high` on mistral-small-latest / mistral-medium-3.5; `low` and `medium`
    // are rejected with HTTP 400 (`invalid_request_invalid_args`).
    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Effort"),
            icon: "brain",
            kind: .segmented([
                ModelOptionSegment(id: "none", label: L("None")),
                ModelOptionSegment(id: "high", label: L("High")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("high")
    ]
}

// MARK: - Z.ai GLM Reasoning Profile

/// Z.ai GLM models hosted by Mistral (e.g. `zai-glm-5-2`). Mistral serves these
/// third-party open models unmodified behind its own chat-completions API, so
/// they inherit Mistral's platform-level adjustable-reasoning contract rather
/// than any GLM-native thinking switch. `reasoning_effort` on these models
/// accepts `none`, `high`, and `max`. Mistral's reasoning docs only document
/// `none`/`high` (with `high` recommended for agentic/code use); `max` is not
/// in the docs but is accepted in practice (verified empirically, 2026-08:
/// the model's effort ladder collapses low/medium into `high` and keeps `max`
/// as a distinct top tier). `low`/`medium` are therefore not offered as their
/// own levels, and sending an unaccepted value returns HTTP 400. The match is
/// on the bare `zai-glm` prefix
/// so future GLM revisions hosted the same way are covered without a registry
/// edit.
struct ZaiGlmReasoningProfile: ModelProfile {
    static let displayName = "Reasoning Effort"

    static func matches(modelId: String) -> Bool {
        let bare =
            modelId.lowercased().split(separator: "/").last.map(String.init)
            ?? modelId.lowercased()
        return bare.hasPrefix("zai-glm")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Effort"),
            icon: "brain",
            kind: .segmented([
                ModelOptionSegment(id: "none", label: L("None")),
                ModelOptionSegment(id: "high", label: L("High")),
                ModelOptionSegment(id: "max", label: L("Max")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("high")
    ]
}

// MARK: - Qwen Thinking Profile

/// Qwen3 / Qwen3.5 / Qwen4 / QwQ models — supports toggling thinking via `enable_thinking`
/// chat template kwarg (and `reasoning_effort` on Ollama `/v1`).
/// Excludes Coder variants which are non-thinking only.
struct QwenThinkingProfile: ModelProfile {
    static let displayName = "Qwen Thinking"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        guard !lower.contains("coder") else { return false }
        return lower.contains("qwen3") || lower.contains("qwen4") || lower.contains("qwq")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "disableThinking",
            label: L("Disable Thinking"),
            icon: "brain.head.profile",
            kind: .toggle(default: true),
            help: disableThinkingHelp
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "disableThinking": .bool(true)
    ]

    static let thinkingOption: (id: String, inverted: Bool)? = ("disableThinking", true)
}

// MARK: - MiniCPM-o Thinking Profile

/// OpenBMB MiniCPM-o 5.5 (`model_type=minicpmo`) — omnimodal hybrid
/// GatedDeltaNet + Attention + MoE bundles whose chat template reads an
/// `enable_thinking` Jinja kwarg and defaults thinking OFF (`<think>\n\n</think>\n\n`)
/// unless `enable_thinking=true`. Exposes the native toggle in both the Chat
/// Model Selector and Advanced Agent Configuration while keeping absent values
/// untouched so the bundle template/runtime defaults stay authoritative.
struct MiniCPMOThinkingProfile: ModelProfile {
    static let displayName = "MiniCPM-o Thinking"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.contains("minicpm-o") || lower.contains("minicpm_o") || lower.contains("minicpmo")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "disableThinking",
            label: L("Disable Thinking"),
            icon: "brain.head.profile",
            kind: .toggle(default: true),
            help: disableThinkingHelp
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "disableThinking": .bool(true)
    ]

    static let thinkingOption: (id: String, inverted: Bool)? = ("disableThinking", true)
}

// MARK: - Nemotron-3 Thinking Profile

/// Nemotron-3 reasoning models — `model_type=nemotron_h` hybrid
/// Mamba+Attn+MoE bundles whose chat template reads an `enable_thinking`
/// kwarg. Osaurus exposes the toggle but does not synthesize a reasoning mode:
/// absent values must let the model bundle/runtime decide.
///
/// Match excludes `coder` variants (none ship today, but mirroring
/// `QwenThinkingProfile`'s shape for consistency if NVIDIA publishes one).
struct NemotronThinkingProfile: ModelProfile {
    static let displayName = "Nemotron Thinking"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return ModelFamilyNames.isNemotronThinkingFamily(modelId) && !lower.contains("coder")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "disableThinking",
            label: L("Disable Thinking"),
            icon: "brain.head.profile",
            kind: .toggle(default: true),
            help: disableThinkingHelp
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "disableThinking": .bool(true)
    ]

    static let thinkingOption: (id: String, inverted: Bool)? = ("disableThinking", true)
}

// MARK: - Laguna Thinking Profile

/// Poolside Laguna (`model_type=laguna`) — agentic-coding 33B/3B-active MoE
/// whose chat template (`laguna_glm_thinking_v5/chat_template.jinja`)
/// reads an `enable_thinking` Jinja kwarg. Osaurus exposes the native switch
/// while leaving absent values absent so the shipped template/runtime defaults
/// remain authoritative. Laguna S 2.1 serving defaults thinking ON through
/// `default_chat_template_kwargs.enable_thinking=true`, so the display default
/// is the inverted stored form `disableThinking=false`.
///
/// Match is `laguna` substring lower-cased; covers any future Laguna
/// variant (e.g. Laguna-S, Laguna-M) without a registry edit. There is
/// no `coder` exclusion because Laguna IS the coder family — exclusion
/// would be a no-op.
struct LagunaThinkingProfile: ModelProfile {
    static let displayName = "Laguna Thinking"

    static func matches(modelId: String) -> Bool {
        return modelId.lowercased().contains("laguna")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "disableThinking",
            label: L("Disable Thinking"),
            icon: "brain.head.profile",
            kind: .toggle(default: false),
            help: disableThinkingHelp
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "disableThinking": .bool(false)
    ]

    static let thinkingOption: (id: String, inverted: Bool)? = ("disableThinking", true)
}

// MARK: - Hy4 Reasoning Profile

/// Tencent Hunyuan v4 / Hy4.1-flash (`model_type=hy_v4_flash`) uses a strict
/// `reasoning_effort` kwarg (`no_think` / `high`, defaulting to `high`) and
/// `<think:opensource>` / `</think:opensource>` reasoning envelopes.
struct Hy4ReasoningProfile: ModelProfile {
    static let displayName = "Hy4 Reasoning"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.contains("hy4")
            || lower.contains("hy-v4")
            || lower.contains("hy_v4")
            || lower.contains("hyv4")
            || lower.contains("hunyuan-v4")
            || lower.contains("hunyuan_v4")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Effort"),
            icon: "brain",
            kind: .segmented([
                ModelOptionSegment(id: "none", label: L("None")),
                ModelOptionSegment(id: "high", label: L("High")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("high")
    ]

    static func normalizedEffort(_ value: String) -> String {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "no_think", "nothink", "none", "off", "disabled", "false":
            return "no_think"
        default:
            return "high"
        }
    }
}

// MARK: - Hy3 Reasoning Profile

/// Tencent Hunyuan v3 / Hy3 (`model_type=hy_v3`) uses a `reasoning_effort`
/// chat-template kwarg instead of the boolean `enable_thinking` convention.
/// The shipped template defaults to `no_think` and opens `<think>` only for
/// `low` / `high`, so expose the native effort values rather than mapping it
/// through the generic Disable Thinking toggle.
struct Hy3ReasoningProfile: ModelProfile {
    static let displayName = "Hy3 Reasoning"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.contains("hy3")
            || lower.contains("hy-v3")
            || lower.contains("hy_v3")
            || lower.contains("hunyuan-v3")
            || lower.contains("hunyuan_v3")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Reasoning Effort"),
            icon: "brain.head.profile",
            kind: .segmented([
                ModelOptionSegment(id: "no_think", label: L("Off")),
                ModelOptionSegment(id: "low", label: L("Low")),
                ModelOptionSegment(id: "high", label: L("High")),
            ])
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "reasoningEffort": .string("no_think")
    ]

    static func normalizedEffort(_ value: String) -> String {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "no_think", "none", "off", "disabled", "false":
            return "no_think"
        case "low":
            return "low"
        case "high", "medium", "max", "maximum":
            return "high"
        default:
            return "no_think"
        }
    }
}

// MARK: - Ling Runtime Profile

/// Ling-2.6 Flash (`model_type=bailing_hybrid`) uses an `enable_thinking`
/// chat-template kwarg to choose the upstream "detailed thinking on/off"
/// directive. Osaurus only forwards explicit user/API choices; this is a
/// template mode, not an output-shaping guard.
struct LingRuntimeProfile: ModelProfile {
    static let displayName = "Ling"

    static func matches(modelId: String) -> Bool {
        ModelFamilyNames.isLingFamily(modelId)
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "disableThinking",
            label: L("Disable Thinking"),
            icon: "brain.head.profile",
            kind: .toggle(default: true),
            help: disableThinkingHelp
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "disableThinking": .bool(true)
    ]

    static let thinkingOption: (id: String, inverted: Bool)? = ("disableThinking", true)
}

// MARK: - Zaya Thinking Profile

/// ZAYA1 (Zyphra; `model_type=zaya`) — hybrid CCA-attention bundles
/// (BF16 base + JANGTQ2 / JANGTQ4 / MXFP4 routed-expert variants). ZAYA is
/// reasoning-capable, but its template default is a closed/no-thinking
/// assistant prefix (`think_in_template=false`): callers may opt in with
/// `enable_thinking=true` to open a reasoning block. The profile exposes the
/// standard Disable Thinking toggle without injecting a default into requests.
struct ZayaThinkingProfile: ModelProfile {
    static let displayName = "Zaya Thinking"

    static func matches(modelId: String) -> Bool {
        ModelFamilyNames.isZayaFamily(modelId)
            && !ModelFamilyNames.isZayaVLFamily(modelId)
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "disableThinking",
            label: L("Disable Thinking"),
            icon: "brain.head.profile",
            kind: .toggle(default: true),
            help: disableThinkingHelp
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "disableThinking": .bool(true)
    ]

    static let thinkingOption: (id: String, inverted: Bool)? = ("disableThinking", true)
}

// MARK: - Gemma 4 Runtime Profile

/// Gemma-4 chat templates expose an `enable_thinking` kwarg and pipe-wrapped
/// `<|think|>` markers. Expose the same Thinking control as other local
/// reasoning models, but do not synthesize a hidden request default:
/// omitted options still let the model bundle/runtime decide.
struct Gemma4RuntimeProfile: ModelProfile {
    static let displayName = "Gemma 4"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.contains("gemma-4") || lower.contains("gemma4")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "disableThinking",
            label: L("Disable Thinking"),
            icon: "brain.head.profile",
            kind: .toggle(default: true),
            help: disableThinkingHelp
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "disableThinking": .bool(true)
    ]

    static let thinkingOption: (id: String, inverted: Bool)? = ("disableThinking", true)
}

// MARK: - Auto Thinking Profile (chat-template driven)

/// Fallback profile that activates for locally-installed models whose chat
/// template exposes an `enable_thinking` kwarg and uses thinking markers the
/// runtime can process. Registered last so that explicit family profiles
/// (Qwen, Venice, etc.) still win when they match.
struct AutoThinkingProfile: ModelProfile {
    static let displayName = "Thinking"

    static func matches(modelId: String) -> Bool {
        LocalReasoningCapability.capability(forModelId: modelId).isToggleableThinking
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "disableThinking",
            label: L("Disable Thinking"),
            icon: "brain.head.profile",
            kind: .toggle(default: false),
            help: disableThinkingHelp
        )
    ]

    static let defaults: [String: ModelOptionValue] = [
        "disableThinking": .bool(false)
    ]

    static let thinkingOption: (id: String, inverted: Bool)? = ("disableThinking", true)
}

// MARK: - Shared Segments

private let geminiAspectRatioSegments: [ModelOptionSegment] = [
    ModelOptionSegment(id: "auto", label: L("Auto")),
    ModelOptionSegment(id: "1:1", label: "1:1"),
    ModelOptionSegment(id: "2:3", label: "2:3"),
    ModelOptionSegment(id: "3:2", label: "3:2"),
    ModelOptionSegment(id: "3:4", label: "3:4"),
    ModelOptionSegment(id: "4:3", label: "4:3"),
    ModelOptionSegment(id: "4:5", label: "4:5"),
    ModelOptionSegment(id: "5:4", label: "5:4"),
    ModelOptionSegment(id: "9:16", label: "9:16"),
    ModelOptionSegment(id: "16:9", label: "16:9"),
    ModelOptionSegment(id: "21:9", label: "21:9"),
]

private let geminiExtendedAspectRatioSegments: [ModelOptionSegment] = [
    ModelOptionSegment(id: "auto", label: L("Auto")),
    ModelOptionSegment(id: "1:1", label: "1:1"),
    ModelOptionSegment(id: "1:4", label: "1:4"),
    ModelOptionSegment(id: "1:8", label: "1:8"),
    ModelOptionSegment(id: "2:3", label: "2:3"),
    ModelOptionSegment(id: "3:2", label: "3:2"),
    ModelOptionSegment(id: "3:4", label: "3:4"),
    ModelOptionSegment(id: "4:1", label: "4:1"),
    ModelOptionSegment(id: "4:3", label: "4:3"),
    ModelOptionSegment(id: "4:5", label: "4:5"),
    ModelOptionSegment(id: "5:4", label: "5:4"),
    ModelOptionSegment(id: "8:1", label: "8:1"),
    ModelOptionSegment(id: "9:16", label: "9:16"),
    ModelOptionSegment(id: "16:9", label: "16:9"),
    ModelOptionSegment(id: "21:9", label: "21:9"),
]

private let disableThinkingHelp = L(
    "When on, the model answers right away without reasoning first. Turn it off for harder questions."
)

private let geminiOutputTypeSegments: [ModelOptionSegment] = [
    ModelOptionSegment(id: "textAndImage", label: L("Text & Image")),
    ModelOptionSegment(id: "imageOnly", label: L("Image Only")),
]

// MARK: - Gemini Image Models

/// The Gemini image-generation profiles, most specific first. Matching one
/// of these is what makes a model an image model on the wire
/// (`responseModalities`, `imageConfig`, non-streaming `generateContent`),
/// so a Nano Banana id that matches none of them is sent as plain text chat.
enum GeminiImageModels {
    static let profiles: [any ModelProfile.Type] = [
        GeminiNanoBanana3ImageProfile.self,
        GeminiNanoBanana21ImageProfile.self,
        GeminiFlashLiteImageProfile.self,
        Gemini31FlashImageProfile.self,
        GeminiProImageProfile.self,
        GeminiFlashImageProfile.self,
    ]

    static func isImageModel(_ modelId: String) -> Bool {
        profiles.contains { $0.matches(modelId: modelId) }
    }
}

// MARK: - Gemini Nano Banana 3 Image Profile

/// Gemini Nano Banana 3 (`gemini-nano-banana-3`) — extended aspect ratios
/// (14 presets including 1:4/4:1/1:8/8:1), 1K/2K/4K/8K output, native alpha
/// transparency (`background`), specialized tasks (`UPSCALE`, `SVG_LAYERING`),
/// and configurable thinking levels (`MINIMAL`, `MEDIUM`, `HIGH`), per the
/// Gemini Nano Banana 3 docs (audited 2026-12). Must precede
/// `GeminiProImageProfile`, whose `nano-banana` match would otherwise shadow
/// it with the legacy 1K–4K standard-ratio profile.
struct GeminiNanoBanana3ImageProfile: ModelProfile {
    static let displayName = "Image Generation (Nano Banana 3)"

    static let aspectRatios: [String] = [
        "1:1", "1:4", "1:8", "2:3", "3:2", "3:4", "4:1", "4:3", "4:5", "5:4", "8:1", "9:16", "16:9", "21:9",
    ]
    static let resolutions: [String] = ["1K", "2K", "4K", "8K"]
    static let backgrounds: [String] = ["auto", "opaque", "transparent"]
    static let tasks: [String] = ["generate", "upscale", "svg_layering"]
    static let thinkingLevels: [String] = ["minimal", "medium", "high"]
    static let maxSourceImages: Int = 14

    static func matches(modelId: String) -> Bool {
        modelId.lowercased().contains("nano-banana-3")
    }

    /// Normalize a UI/tool/workflow background choice into the Gemini
    /// `generateContent` `imageConfig.background` wire literal (`"OPAQUE"` or
    /// `"TRANSPARENT"`). `"auto"` and nil return `nil` so the model decides.
    static func wireBackground(for value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return nil }
        switch raw {
        case "opaque": return "OPAQUE"
        case "transparent": return "TRANSPARENT"
        case "auto": return nil
        default: return nil
        }
    }

    /// Normalize a UI/tool/workflow task choice into the Gemini
    /// `generateContent` `imageConfig.task` wire literal (`"UPSCALE"` or
    /// `"SVG_LAYERING"`). `"generate"` and nil return `nil`.
    static func wireTask(for value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return nil }
        switch raw {
        case "upscale": return "UPSCALE"
        case "svglayering", "svg_layering", "svg-layering": return "SVG_LAYERING"
        case "generate", "auto", "default": return nil
        default: return nil
        }
    }

    /// Normalize a thinking level (`minimal`/`medium`/`high`) into the Gemini
    /// `thinkingConfig.thinkingLevel` wire literal (`MINIMAL`/`MEDIUM`/`HIGH`).
    static func wireThinkingLevel(for value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            thinkingLevels.contains(raw)
        else { return nil }
        return raw.uppercased()
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "aspectRatio",
            label: L("Aspect Ratio"),
            icon: "aspectratio",
            kind: .segmented(geminiExtendedAspectRatioSegments)
        ),
        ModelOptionDefinition(
            id: "imageSize",
            label: L("Resolution"),
            icon: "arrow.up.right.and.arrow.down.left",
            kind: .segmented([
                ModelOptionSegment(id: "auto", label: L("Auto")),
                ModelOptionSegment(id: "1K", label: "1K"),
                ModelOptionSegment(id: "2K", label: "2K"),
                ModelOptionSegment(id: "4K", label: "4K"),
                ModelOptionSegment(id: "8K", label: "8K"),
            ]),
            help: L("Higher resolutions take longer and cost more. Auto lets the model pick (1K default; 2K for Layered SVG).")
        ),
        ModelOptionDefinition(
            id: "imageBackground",
            label: L("Background"),
            icon: "checkerboard.rectangle",
            kind: .segmented([
                ModelOptionSegment(id: "auto", label: L("Auto")),
                ModelOptionSegment(id: "opaque", label: L("Opaque")),
                ModelOptionSegment(id: "transparent", label: L("Transparent")),
            ]),
            help: L("Transparent requests a 4-channel RGBA PNG cutout. Ignored for Layered SVG.")
        ),
        ModelOptionDefinition(
            id: "imageTask",
            label: L("Mode"),
            icon: "square.3.layers.3d",
            kind: .segmented([
                ModelOptionSegment(id: "generate", label: L("Generate")),
                ModelOptionSegment(id: "upscale", label: L("Upscale")),
                ModelOptionSegment(id: "svgLayering", label: L("Layered SVG")),
            ]),
            help: L("Upscale enhances an attached image to 2K/4K/8K. Layered SVG returns an editable SVG file and a PNG preview.")
        ),
        ModelOptionDefinition(
            id: "reasoningEffort",
            label: L("Thinking"),
            icon: "brain",
            kind: .segmented([
                ModelOptionSegment(id: "minimal", label: L("Minimal")),
                ModelOptionSegment(id: "medium", label: L("Medium")),
                ModelOptionSegment(id: "high", label: L("High")),
            ]),
            help: L("Higher thinking improves dense text, layout accuracy, and layer separation.")
        ),
        ModelOptionDefinition(
            id: "outputType",
            label: L("Output"),
            icon: "photo.on.rectangle",
            kind: .segmented(geminiOutputTypeSegments),
            help: L("Text & Image can reply with words alongside the picture. Image Only returns just the picture.")
        ),
    ]

    static let defaults: [String: ModelOptionValue] = [
        "aspectRatio": .string("auto"),
        "imageSize": .string("auto"),
        "imageBackground": .string("auto"),
        "imageTask": .string("generate"),
        "reasoningEffort": .string("medium"),
        "outputType": .string("textAndImage"),
    ]
}

// MARK: - Gemini Nano Banana 2.1 Image Profile

/// Gemini Nano Banana 2.1 (`gemini-nano-banana-2.1`) — the extended aspect
/// ratios (including 1:4/4:1/1:8/8:1) at 1K/2K/4K, per the Gemini image docs
/// (audited 2026-11). Unlike 3.1 Flash Image it has no 512px tier. Must
/// precede `GeminiProImageProfile`, whose `nano-banana` match would
/// otherwise limit it to the standard ratios.
struct GeminiNanoBanana21ImageProfile: ModelProfile {
    static let displayName = "Image Generation (Nano Banana 2.1)"

    static func matches(modelId: String) -> Bool {
        modelId.lowercased().contains("nano-banana-2.1")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "aspectRatio",
            label: L("Aspect Ratio"),
            icon: "aspectratio",
            kind: .segmented(geminiExtendedAspectRatioSegments)
        ),
        ModelOptionDefinition(
            id: "imageSize",
            label: L("Resolution"),
            icon: "arrow.up.right.and.arrow.down.left",
            kind: .segmented([
                ModelOptionSegment(id: "auto", label: L("Auto")),
                ModelOptionSegment(id: "1K", label: "1K"),
                ModelOptionSegment(id: "2K", label: "2K"),
                ModelOptionSegment(id: "4K", label: "4K"),
            ]),
            help: L("Higher resolutions take longer and cost more. Auto lets the model pick.")
        ),
        ModelOptionDefinition(
            id: "outputType",
            label: L("Output"),
            icon: "photo.on.rectangle",
            kind: .segmented(geminiOutputTypeSegments),
            help: L("Text & Image can reply with words alongside the picture. Image Only returns just the picture.")
        ),
    ]

    static let defaults: [String: ModelOptionValue] = [
        "aspectRatio": .string("auto"),
        "imageSize": .string("auto"),
        "outputType": .string("textAndImage"),
    ]
}

// MARK: - Gemini 3.1 Flash Lite Image Profile (Nano Banana 2 Lite)

/// Gemini 3.1 Flash Lite Image (`gemini-3.1-flash-lite-image`) — the
/// standard aspect ratios and output type only. It renders 1K and rejects
/// 2K/4K (Gemini image docs, audited 2026-11), so there is no resolution
/// control.
struct GeminiFlashLiteImageProfile: ModelProfile {
    static let displayName = "Image Generation (Flash Lite)"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.contains("gemini-3.1-flash-lite") && lower.contains("image")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "aspectRatio",
            label: L("Aspect Ratio"),
            icon: "aspectratio",
            kind: .segmented(geminiAspectRatioSegments)
        ),
        ModelOptionDefinition(
            id: "outputType",
            label: L("Output"),
            icon: "photo.on.rectangle",
            kind: .segmented(geminiOutputTypeSegments),
            help: L("Text & Image can reply with words alongside the picture. Image Only returns just the picture.")
        ),
    ]

    static let defaults: [String: ModelOptionValue] = [
        "aspectRatio": .string("auto"),
        "outputType": .string("textAndImage"),
    ]
}

// MARK: - Gemini 3.1 Flash Image Profile (Nano Banana 2)

/// Gemini 3.1 Flash Image Preview — supports extended aspect ratios
/// (including 1:4/4:1/1:8/8:1), resolution (512px/1K/2K/4K), and output
/// type. Excludes the Lite variant, which supports only 1K output and has
/// its own `GeminiFlashLiteImageProfile`.
struct Gemini31FlashImageProfile: ModelProfile {
    static let displayName = "Image Generation (3.1 Flash)"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.contains("gemini-3.1") && lower.contains("flash") && lower.contains("image")
            && !lower.contains("lite")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "aspectRatio",
            label: L("Aspect Ratio"),
            icon: "aspectratio",
            kind: .segmented(geminiExtendedAspectRatioSegments)
        ),
        ModelOptionDefinition(
            id: "imageSize",
            label: L("Resolution"),
            icon: "arrow.up.right.and.arrow.down.left",
            kind: .segmented([
                ModelOptionSegment(id: "auto", label: L("Auto")),
                ModelOptionSegment(id: "512px", label: "0.5K"),
                ModelOptionSegment(id: "1K", label: "1K"),
                ModelOptionSegment(id: "2K", label: "2K"),
                ModelOptionSegment(id: "4K", label: "4K"),
            ]),
            help: L("Higher resolutions take longer and cost more. Auto lets the model pick.")
        ),
        ModelOptionDefinition(
            id: "outputType",
            label: L("Output"),
            icon: "photo.on.rectangle",
            kind: .segmented(geminiOutputTypeSegments),
            help: L("Text & Image can reply with words alongside the picture. Image Only returns just the picture.")
        ),
    ]

    static let defaults: [String: ModelOptionValue] = [
        "aspectRatio": .string("auto"),
        "imageSize": .string("auto"),
        "outputType": .string("textAndImage"),
    ]
}

// MARK: - Gemini 3 Pro Image Profile (Nano Banana Pro)

/// Gemini 3 Pro Image Preview — supports aspect ratio, resolution (1K/2K/4K), and output type.
struct GeminiProImageProfile: ModelProfile {
    static let displayName = "Image Generation (Pro)"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.contains("nano-banana")
            || (lower.contains("gemini-3") && lower.contains("pro") && lower.contains("image"))
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "aspectRatio",
            label: L("Aspect Ratio"),
            icon: "aspectratio",
            kind: .segmented(geminiAspectRatioSegments)
        ),
        ModelOptionDefinition(
            id: "imageSize",
            label: L("Resolution"),
            icon: "arrow.up.right.and.arrow.down.left",
            kind: .segmented([
                ModelOptionSegment(id: "auto", label: L("Auto")),
                ModelOptionSegment(id: "1K", label: "1K"),
                ModelOptionSegment(id: "2K", label: "2K"),
                ModelOptionSegment(id: "4K", label: "4K"),
            ]),
            help: L("Higher resolutions take longer and cost more. Auto lets the model pick.")
        ),
        ModelOptionDefinition(
            id: "outputType",
            label: L("Output"),
            icon: "photo.on.rectangle",
            kind: .segmented(geminiOutputTypeSegments),
            help: L("Text & Image can reply with words alongside the picture. Image Only returns just the picture.")
        ),
    ]

    static let defaults: [String: ModelOptionValue] = [
        "aspectRatio": .string("auto"),
        "imageSize": .string("auto"),
        "outputType": .string("textAndImage"),
    ]
}

// MARK: - Gemini Flash Image Profile (Nano Banana)

/// Gemini 2.5 Flash Image — supports aspect ratio and output type (no resolution control).
struct GeminiFlashImageProfile: ModelProfile {
    static let displayName = "Image Generation"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.contains("flash") && lower.contains("image") && !lower.contains("gemini-3")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "aspectRatio",
            label: L("Aspect Ratio"),
            icon: "aspectratio",
            kind: .segmented(geminiAspectRatioSegments)
        ),
        ModelOptionDefinition(
            id: "outputType",
            label: L("Output"),
            icon: "photo.on.rectangle",
            kind: .segmented(geminiOutputTypeSegments),
            help: L("Text & Image can reply with words alongside the picture. Image Only returns just the picture.")
        ),
    ]

    static let defaults: [String: ModelOptionValue] = [
        "aspectRatio": .string("auto"),
        "outputType": .string("textAndImage"),
    ]
}

// MARK: - Venice AI Model Profile

/// Venice AI models — supports web search, thinking control, and Venice system prompt toggle.
/// See https://docs.venice.ai/api-reference/api-spec for venice_parameters details.
///
/// Match caveat: picker model ids are prefixed with a slug of the
/// user-visible provider NAME (`RemoteProviderManager.cachedAvailableModels`),
/// so `venice-ai/` relies on the provider keeping its preset name
/// "Venice AI". A renamed Venice provider loses these options in the UI;
/// the wire side is unaffected because `buildVeniceParameters` gates on the
/// venice.ai host, not this prefix.
struct VeniceModelProfile: ModelProfile {
    static let displayName = "Venice AI"

    static func matches(modelId: String) -> Bool {
        let lower = modelId.lowercased()
        return lower.hasPrefix("venice-ai/")
    }

    static let options: [ModelOptionDefinition] = [
        ModelOptionDefinition(
            id: "enableWebSearch",
            label: L("Web Search"),
            icon: "magnifyingglass",
            kind: .segmented([
                ModelOptionSegment(id: "off", label: L("Off")),
                ModelOptionSegment(id: "on", label: L("On")),
                ModelOptionSegment(id: "auto", label: L("Auto")),
            ]),
            help: L("Lets Venice search the web before it answers. Auto lets the model decide when a search is needed.")
        ),
        ModelOptionDefinition(
            id: "disableThinking",
            label: L("Disable Thinking"),
            icon: "brain.head.profile",
            kind: .toggle(default: true),
            help: disableThinkingHelp
        ),
        ModelOptionDefinition(
            id: "includeVeniceSystemPrompt",
            label: L("Venice System Prompt"),
            icon: "text.bubble",
            kind: .toggle(default: true),
            help: L("Adds Venice's own instructions to the conversation alongside yours. Turn it off to use only your instructions.")
        ),
    ]

    static let defaults: [String: ModelOptionValue] = [
        "enableWebSearch": .string("off"),
        "disableThinking": .bool(true),
        "includeVeniceSystemPrompt": .bool(true),
    ]

    static let thinkingOption: (id: String, inverted: Bool)? = ("disableThinking", true)
}
