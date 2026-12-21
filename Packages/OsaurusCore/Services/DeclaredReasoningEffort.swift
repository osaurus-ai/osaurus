//
//  DeclaredReasoningEffort.swift
//  osaurus
//
//  Bundle-declared reasoning-effort contract for local models.
//
//  Qwen3.8 introduced a `reasoning_effort` CHAT-TEMPLATE kwarg whose value set
//  is closed: the template `raise_exception`s on anything outside
//  low/medium/xhigh. Forwarding the app's generic effort ladder verbatim
//  (`high`, `max`) therefore hard-fails the prompt render. The JANG converter
//  stamps the accepted set into `jang_config.json` so serving layers can
//  constrain pickers and snap requests without hardcoding per-release lists:
//
//      "reasoning": {
//        "supported_reasoning_efforts": ["low", "medium", "xhigh"],   // ascending
//        "default_reasoning_effort":    "xhigh",
//        "reasoning_effort_transport":  "chat_template_kwarg",
//        "preserve_thinking_supported": true,
//        "preserve_thinking_default":   true,
//        "preserve_thinking_transport": "chat_template_kwarg"
//      }
//
//  The block lives at the jang_config top level on new stamps and under
//  `chat.reasoning` on earlier converter output (DSV4-Flash); both nestings
//  are accepted here so a stamper-side placement choice can never silently
//  disable the constraint.
//
//  Absence semantics are deliberate and directional: a reasoning block WITHOUT
//  `supported_reasoning_efforts` means the model has NO effort control (Qwen3.6
//  stamps stay keyless because that template ignores the kwarg entirely) — not
//  "unconstrained, send anything". Verified 2026-08-14: no other local bundle's
//  template reads `reasoning_effort`, so omitting the kwarg for keyless stamped
//  bundles is render-identical everywhere it applies.
//
//  Raw HF bundles carry no jang_config, so a template-derived fallback parses
//  the accepted set straight out of the template's own closed-set guard
//  (`… reasoning_effort … not in ('xhigh', 'medium', 'low')`) — the exact
//  construct that makes the constraint necessary in the first place.
//

import Foundation
import MLXLMCommon

enum DeclaredReasoningEffort {
    /// What the bundle says about the `reasoning_effort` kwarg.
    enum Control: Equatable, Sendable {
        /// Closed accepted set (bundle order, stamped ascending) plus the
        /// publisher default the template resolves when the kwarg is absent.
        case levels([String], defaultLevel: String?)
        /// The model has no effort tiers: never send the kwarg. Also the
        /// honest downgrade when a declared transport is one this app does
        /// not know how to deliver.
        case noEffortControl
        /// One native effort with no UI control. Explicit values must reach
        /// the engine contract validator, not be silently dropped or snapped.
        case fixedNativeEffort(String)
        /// Named modes, each a declared set of chat-template kwargs
        /// (`jang_config.capabilities.reasoning_modes`; Nemotron 3.5:
        /// on = `enable_thinking`, medium = `enable_thinking` + `medium_effort`,
        /// off = `enable_thinking: false`). Levels are app ladder ids ascending
        /// ("on" maps to `high`, "off" is the `none` rail); `kwargs[level]` is
        /// sent verbatim and nothing else is invented.
        case modeKwargs(
            [String], defaultLevel: String?, kwargs: [String: [String: ReasoningModeValue]])
    }

    /// A declared template-kwarg value (bool or string only).
    enum ReasoningModeValue: Equatable, Sendable {
        case bool(Bool)
        case string(String)

        var sendable: any Sendable {
            switch self {
            case .bool(let value): return value
            case .string(let value): return value
            }
        }
    }

    /// Declared support for the `preserve_thinking` chat-template kwarg
    /// (Qwen3.8: keeps historical `<think>` blocks in the prompt; default
    /// true). Presence of this value means the kwarg may be sent.
    struct PreserveThinking: Equatable, Sendable {
        /// The template's resolved default when the kwarg is absent, when the
        /// stamp declares it. Display/policy metadata — never synthesized
        /// into a render context.
        let defaultOn: Bool?
    }

    struct Declaration: Equatable, Sendable {
        let control: Control?
        let preserveThinking: PreserveThinking?
    }

    // MARK: - Cached per-model resolution

    private static nonisolated let cache = ModelMetadataCache<Declaration?>()

    /// Test seam: when set, resolution consults this instead of disk so unit
    /// tests can exercise adapter/registry behavior without installing model
    /// bundles. Mirrors `ExternalModelLocator.testRootsOverride`'s role.
    static nonisolated(unsafe) var testDeclarationOverride: (@Sendable (String) -> Declaration?)?

    /// Task-local test seam: isolates per-test declarations when test suites run
    /// concurrently, avoiding races on the process-global `testDeclarationOverride`.
    @TaskLocal static var taskDeclarationOverride: (@Sendable (String) -> Declaration?)?

    static func declaration(forModelId modelId: String) -> Declaration? {
        if let override = taskDeclarationOverride {
            return override(modelId)
        }
        if let override = testDeclarationOverride {
            return override(modelId)
        }
        let key = modelId.lowercased()
        if let hit = cache.lookup(key) { return hit }
        if Thread.isMainThread {
            scheduleBackgroundResolve(key: key, modelId: modelId)
            return nil
        }
        while true {
            if let hit = cache.lookup(key) { return hit }
            guard let generation = cache.begin(key, background: false) else { continue }
            let resolved = resolve(modelId: modelId)
            let provisional = resolved == nil && !ModelManager.isLocalModelsCacheWarm
            if cache.finish(key, generation: generation,
                value: provisional ? nil : .some(resolved), background: false) {
                return resolved
            }
        }
    }

    static func control(forModelId modelId: String) -> Control? {
        declaration(forModelId: modelId)?.control
    }

    /// Authoritative off-main lookup for async dispatch paths (mirrors
    /// `LocalReasoningCapability.resolveForDispatch`). Prevents a cold-cache
    /// main-thread caller from receiving a provisional `nil`.
    static func resolveForDispatch(modelId: String) async -> Control? {
        if let override = taskDeclarationOverride {
            return override(modelId)?.control
        }
        if let override = testDeclarationOverride {
            return override(modelId)?.control
        }
        await ModelManager.awaitLocalModelsCacheReadyForDispatch()
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: control(forModelId: modelId))
            }
        }
    }

    /// Whether the bundle has been read, so a nil control means it has
    /// none rather than that the read hasn't finished. Starts the read.
    static func isResolved(forModelId modelId: String) -> Bool {
        if testDeclarationOverride != nil { return true }
        _ = declaration(forModelId: modelId)
        return cache.lookup(modelId.lowercased()) != nil
    }

    static func preserveThinking(forModelId modelId: String) -> PreserveThinking? {
        declaration(forModelId: modelId)?.preserveThinking
    }

    /// Off-main resolution for a main-thread cold miss, deduped per key.
    /// Mirrors `LocalReasoningCapability.scheduleBackgroundDetect`, including
    /// the never-memoize-a-provisional-miss rule while the local-models scan
    /// is still warming.
    private static func scheduleBackgroundResolve(key: String, modelId: String) {
        guard let generation = cache.begin(key, background: true) else { return }
        DispatchQueue.global(qos: .utility).async {
            let resolved = resolve(modelId: modelId)
            let provisionalMiss = resolved == nil && !ModelManager.isLocalModelsCacheWarm
            guard cache.finish(key, generation: generation,
                value: provisionalMiss ? nil : .some(resolved), background: true)
            else { return }
            if !provisionalMiss, resolved != nil {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .localModelsChanged, object: nil)
                }
            }
        }
    }

    /// Call when models are added/removed so the next lookup re-reads stamps.
    static func invalidate() {
        cache.invalidate()
    }

    private static func resolve(modelId: String) -> Declaration? {
        guard let dir = LocalReasoningCapability.localDirectory(forModelId: modelId) else {
            return nil
        }
        if let capability = LocalReasoningCapability.ernieReasoningCapability(at: dir) {
            var kwargs: [String: [String: ReasoningModeValue]] = [
                "none": ["enable_thinking": .bool(false)]
            ]
            for effort in capability.efforts {
                kwargs[effort] = [
                    "enable_thinking": .bool(true),
                    Ernie55EffortPolicy.templateKey: .string(effort),
                ]
            }
            return Declaration(
                control: .modeKwargs(
                    capability.efforts,
                    defaultLevel: Ernie55EffortPolicy.defaultEffort,
                    kwargs: kwargs),
                preserveThinking: nil)
        }
        if let data = LocalReasoningCapability.readSmallConfigFile(
            dir.appendingPathComponent("jang_config.json")),
            let declared = parseJangDeclaration(data: data)
        {
            return declared
        }
        if let template = LocalReasoningCapability.readChatTemplate(at: dir),
            let derived = templateDerivedDeclaration(template: template)
        {
            return derived
        }
        if let trex = trexDeclaration(at: dir) {
            return trex
        }
        return nil
    }

    /// Fallback for GGUF and TREX-inspectable checkpoints whose reasoning
    /// effort tiers are exposed via `TrexBundleInspector`.
    private static func trexDeclaration(at dir: URL) -> Declaration? {
        guard LocalRuntimeBackends.isTrexLinked,
            let inspector = LocalRuntimeBackends.trexBundleInspector,
            let inspection = try? inspector.inspect(directory: dir)
        else { return nil }
        return declaration(from: inspection.reasoning)
    }

    static func declaration(from reasoning: LocalBundleReasoningCapability) -> Declaration? {
        let cleaned = reasoning.reasoningEffortLevels
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }

        let offTokens: Set<String> = ["off", "none", "no_think", "nothink", "disabled"]
        let offEffort = cleaned.first { offTokens.contains($0) }
        var seen: Set<String> = []
        var levels = cleaned.filter { !offTokens.contains($0) && seen.insert($0).inserted }
        guard !levels.isEmpty else { return nil }
        levels.sort { (ladderRank($0) ?? Int.max) < (ladderRank($1) ?? Int.max) }

        if let offEffort {
            var kwargs: [String: [String: ReasoningModeValue]] = [
                "none": ["reasoning_effort": .string(offEffort)]
            ]
            for level in levels {
                kwargs[level] = ["reasoning_effort": .string(level)]
            }
            return Declaration(
                control: .modeKwargs(levels, defaultLevel: nil, kwargs: kwargs),
                preserveThinking: nil
            )
        }
        if reasoning.hasEnableThinkingKwarg {
            return Declaration(
                control: .levels(levels, defaultLevel: nil),
                preserveThinking: nil
            )
        }
        var kwargs: [String: [String: ReasoningModeValue]] = [:]
        for level in levels {
            kwargs[level] = ["reasoning_effort": .string(level)]
        }
        return Declaration(
            control: .modeKwargs(levels, defaultLevel: nil, kwargs: kwargs),
            preserveThinking: nil
        )
    }

    // MARK: - jang_config parse (pure, testable)

    /// Nil when the config carries no reasoning block at all (then the
    /// template fallback gets its turn). A present block always yields a
    /// declaration — see the absence semantics in the header.
    static func parseJangDeclaration(data: Data) -> Declaration? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let reasoning =
            (root["reasoning"] as? [String: Any])
            ?? ((root["chat"] as? [String: Any])?["reasoning"] as? [String: Any])
        guard let reasoning else {
            if let split = splitChatEfforts(root: root) {
                return Declaration(control: split, preserveThinking: nil)
            }
            if let modes = parseReasoningModes(root: root) ?? flatNativeEfforts(root: root) {
                return Declaration(control: modes, preserveThinking: nil)
            }
            return nil
        }
        return Declaration(
            control: fixedNativeEffort(root: root, reasoning: reasoning)
                ?? nativeThinkingModes(reasoning) ?? toggleEffortList(reasoning) ?? parseControl(reasoning),
            preserveThinking: parsePreserveThinking(reasoning)
        )
    }

    /// The split serving contract uses the same effort kwarg and an explicit
    /// boolean thinking flag. Do not substitute a family ladder or default.
    private static func splitChatEfforts(root: [String: Any]) -> Control? {
        guard let chat = root["chat"] as? [String: Any],
            let thinking = chat["thinking"] as? [String: Any],
            thinking["supported"] as? Bool != false,
            thinking["template_flag"] as? String == "enable_thinking",
            let enabled = thinking["default"] as? Bool,
            let effort = chat["reasoning_effort"] as? [String: Any],
            let raw = effort["values"] as? [String]
        else { return nil }
        let levels = raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard !levels.isEmpty, levels.allSatisfy({ !$0.isEmpty }), Set(levels).count == levels.count else {
            return nil
        }
        let declaredDefault = (effort["default"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let explicitThinking = (chat["template_kwargs_defaults"] as? [String: Any])?["enable_thinking"] as? Bool
        let defaultLevel = (explicitThinking ?? enabled)
            ? declaredDefault.flatMap { levels.contains($0) ? $0 : nil } : "none"
        return .levels(levels, defaultLevel: defaultLevel)
    }

    /// Flat serving contracts are used by multiple architectures. These are
    /// native effort kwargs, not an implied enable_thinking toggle. Absence
    /// of an Off rail must not create an Off button.
    private static func flatNativeEfforts(root: [String: Any]) -> Control? {
        let chat = root["chat"] as? [String: Any]
        let capabilities = root["capabilities"] as? [String: Any]
        for source in [chat, capabilities].compactMap({ $0 }) {
            guard let raw = source["reasoning_efforts"] as? [String] else { continue }
            guard !raw.isEmpty,
                transportIsChatTemplateKwarg(source, key: "reasoning_effort_transport")
            else { return .noEffortControl }
            let efforts = raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard efforts.allSatisfy({ !$0.isEmpty }), Set(efforts).count == efforts.count else {
                return .noEffortControl
            }
            var kwargs: [String: [String: ReasoningModeValue]] = [:]
            var levels: [String] = []
            for effort in efforts {
                let mode = isOffEffort(effort) ? "none" : effort
                guard kwargs[mode] == nil else { return .noEffortControl }
                kwargs[mode] = ["reasoning_effort": .string(effort)]
                if mode != "none" { levels.append(mode) }
            }
            let nativeDefault =
                (source["reasoning_effort_default"] as? String)
                ?? (source["default_reasoning_effort"] as? String)
            let defaultLevel = nativeDefault.flatMap { value -> String? in
                let value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard efforts.contains(value) else { return nil }
                return isOffEffort(value) ? "none" : value
            }
            return .modeKwargs(levels, defaultLevel: defaultLevel, kwargs: kwargs)
        }
        return nil
    }

    static func isOffEffort(_ value: String?) -> Bool {
        guard let value else { return false }
        return ["instruct", "chat", "none", "no_think", "nothink", "off", "disabled", "false"]
            .contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    struct RequestError: LocalizedError {
        let requested: String
        let supported: [String]
        var errorDescription: String? {
            "Unsupported reasoning mode '\(requested)'. This bundle declares: \(supported.joined(separator: ", "))."
        }
    }

    /// UI, API and delegated requests use the same declared mode contract.
    /// An unsupported explicit Off must not silently run the native default.
    static func validateModeRequest(modelId: String, options: [String: ModelOptionValue]) throws {
        guard case .modeKwargs(let levels, let defaultLevel, let kwargs)? = control(forModelId: modelId)
        else { return }
        let effort = options["reasoningEffort"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if options["disableThinking"]?.boolValue == true || isOffEffort(effort) {
            guard kwargs["none"] != nil else {
                throw RequestError(requested: effort ?? "off", supported: levels)
            }
        } else if let effort, !effort.isEmpty,
            kwargs[effort] == nil,
            mode(forNativeEffort: effort, control: .modeKwargs(levels, defaultLevel: defaultLevel, kwargs: kwargs))
                == nil,
            snapped(effort, ontoLevels: levels, defaultLevel: defaultLevel) == nil
        {
            throw RequestError(requested: effort, supported: levels)
        }
    }

    /// Some bundles encode Off as a native effort, rather than reading
    /// `enable_thinking`. Keep that explicit two-mode contract: for example,
    /// think=high / no_think=low must offer Off/High and send low for Off.
    /// A bare low/high effort list does not establish this mapping.
    private static func nativeThinkingModes(_ reasoning: [String: Any]) -> Control? {
        guard reasoning["template_flag"] as? String == "reasoning_effort",
            transportIsChatTemplateKwarg(reasoning, key: "reasoning_effort_transport"),
            let modes = reasoning["modes"] as? [String],
            Set(modes) == ["think", "no_think"], modes.count == 2,
            let declared = reasoning["supported_reasoning_efforts"] as? [String],
            let modeKwargs = reasoning["mode_kwargs"] as? [String: Any],
            let on = modeKwargs["think"] as? [String: String], on.count == 1,
            let off = modeKwargs["no_think"] as? [String: String], off.count == 1,
            let onEffort = on["reasoning_effort"], ladderRank(onEffort) != nil,
            let offEffort = off["reasoning_effort"], offEffort != onEffort,
            Set(declared) == Set([onEffort, offEffort]),
            let defaultMode = reasoning["default_mode"] as? String, modes.contains(defaultMode)
        else { return nil }
        return .modeKwargs(
            [onEffort],
            defaultLevel: defaultMode == "think" ? onEffort : "none",
            kwargs: [
                onEffort: ["reasoning_effort": .string(onEffort)],
                "none": ["reasoning_effort": .string(offEffort)],
            ]
        )
    }

    /// Independent effort tiers and a boolean thinking toggle, both explicitly
    /// named by the bundle. Do not infer this contract from a model family.
    private static func toggleEffortList(_ reasoning: [String: Any]) -> Control? {
        guard reasoning["supported_reasoning_efforts"] == nil,
            reasoning["template_flag"] as? String == "enable_thinking",
            reasoning["effort_flag"] as? String == "reasoning_effort",
            transportIsChatTemplateKwarg(reasoning, key: "reasoning_effort_transport"),
            let modes = reasoning["modes"] as? [String],
            Set(modes) == ["think", "no_think"],
            let raw = reasoning["efforts"] as? [String], !raw.isEmpty
        else { return nil }
        let levels = raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard levels.allSatisfy({ ladderRank($0) != nil }), Set(levels).count == levels.count else {
            return nil
        }
        var kwargs: [String: [String: ReasoningModeValue]] = [:]
        for level in levels {
            kwargs[level] = ["enable_thinking": .bool(true), "reasoning_effort": .string(level)]
        }
        kwargs["none"] = ["enable_thinking": .bool(false)]
        let declaredDefault = reasoning["default_effort"] as? String
        let offByDefault = reasoning["default_enabled"] as? Bool == false
            || reasoning["default_mode"] as? String == "no_think"
        let defaultLevel = offByDefault ? "none"
            : declaredDefault.flatMap { levels.contains($0) ? $0 : nil }
        return .modeKwargs(levels, defaultLevel: defaultLevel, kwargs: kwargs)
    }

    /// Preserve a saved/native API effort when a declared mode uses it as
    /// its transport. The picker id can differ from the native kwarg (Off).
    static func mode(forNativeEffort effort: String, control: Control?) -> String? {
        guard case .modeKwargs(_, _, let kwargs)? = control else { return nil }
        return kwargs.first { $0.value["reasoning_effort"] == .string(effort) }?.key
    }

    /// `capabilities.reasoning_modes`: `{mode: {kwarg: bool|string}}`. Mode
    /// names map onto the app ladder — `on` → `high`, `off` → the `none` rail,
    /// any other ladder name stays itself (`medium`). A mode whose name is not
    /// on the ladder, or whose kwargs are not all bool/string, voids the whole
    /// declaration: a partially understood contract must not be half-applied.
    /// The default is the mode whose kwargs equal the template default
    /// (`jang_config.chat.thinking.default`), else `on`.
    static func parseReasoningModes(root: [String: Any]) -> Control? {
        guard let capabilities = root["capabilities"] as? [String: Any],
            let modes = capabilities["reasoning_modes"] as? [String: Any], !modes.isEmpty
        else { return nil }
        var kwargs: [String: [String: ReasoningModeValue]] = [:]
        for (name, raw) in modes {
            let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let level: String
            switch normalized {
            case "on": level = "high"
            case "off": level = "none"
            default:
                guard ladderRank(normalized) != nil else { return nil }
                level = normalized
            }
            guard let values = raw as? [String: Any], !values.isEmpty else { return nil }
            var mapped: [String: ReasoningModeValue] = [:]
            for (key, value) in values {
                if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                    mapped[key] = .bool(number.boolValue)
                } else if let string = value as? String {
                    mapped[key] = .string(string)
                } else {
                    return nil
                }
            }
            guard kwargs[level] == nil else { return nil }
            kwargs[level] = mapped
        }
        let levels = kwargs.keys.filter { $0 != "none" }
            .sorted { (ladderRank($0) ?? Int.max) < (ladderRank($1) ?? Int.max) }
        guard !levels.isEmpty else { return nil }
        let thinkingDefault = ((root["chat"] as? [String: Any])?["thinking"] as? [String: Any])?[
            "default"] as? Bool
        let defaultLevel: String? =
            thinkingDefault == false ? (kwargs["none"] != nil ? "none" : nil)
            : (levels.contains("high") ? "high" : levels.last)
        return .modeKwargs(levels, defaultLevel: defaultLevel, kwargs: kwargs)
    }

    /// A bundle can have one required native effort while exposing no user
    /// effort list or toggle. Read that distinction from its serving contract;
    /// do not infer it from a model name or from unsupported template branches.
    private static func fixedNativeEffort(
        root: [String: Any], reasoning: [String: Any]
    ) -> Control? {
        guard let capabilities = root["capabilities"] as? [String: Any],
            capabilities["supports_reasoning_toggle"] as? Bool == false,
            let efforts = capabilities["reasoning_efforts"] as? [String], efforts.isEmpty,
            reasoning["supported"] as? Bool == true,
            ((reasoning["supported_reasoning_efforts"] as? [String]) ?? []).isEmpty,
            reasoning["template_flag"] as? String == "reasoning_effort",
            let modes = reasoning["modes"] as? [String], modes.count == 1,
            reasoning["default_mode"] as? String == modes[0],
            let modeKwargs = reasoning["mode_kwargs"] as? [String: Any],
            let kwargs = modeKwargs[modes[0]] as? [String: Any],
            let effort = kwargs["reasoning_effort"] as? String,
            !effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            transportIsChatTemplateKwarg(reasoning, key: "reasoning_effort_transport")
        else { return nil }
        return .fixedNativeEffort(effort)
    }

    /// A declared transport we don't recognize means we cannot deliver the
    /// value — treat the control as absent rather than sending a kwarg the
    /// bundle says travels some other way. An absent transport key keeps the
    /// kwarg convention (the only transport local render supports).
    private static func transportIsChatTemplateKwarg(
        _ reasoning: [String: Any], key: String
    ) -> Bool {
        guard let raw = reasoning[key] as? String else { return true }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == "chat_template_kwarg"
    }

    private static func parseControl(_ reasoning: [String: Any]) -> Control? {
        let rawLevels =
            (reasoning["supported_reasoning_efforts"] as? [String])
            ?? (reasoning["levels"] as? [String])
        guard let raw = rawLevels else {
            return .noEffortControl
        }
        let cleaned = raw
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty,
            transportIsChatTemplateKwarg(reasoning, key: "reasoning_effort_transport")
        else {
            return .noEffortControl
        }
        let offTokens: Set<String> = ["off", "none", "no_think", "disabled"]
        let declaredOffEffort = (reasoning["off_effort"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let inlineOff = cleaned.first { offTokens.contains($0) }
        let offEffort = (declaredOffEffort?.isEmpty == false ? declaredOffEffort : nil) ?? inlineOff
        let levels = cleaned.filter { !offTokens.contains($0) && $0 != offEffort }
        guard !levels.isEmpty else { return .noEffortControl }

        let rawDefault = (
            (reasoning["default_reasoning_effort"] as? String)
            ?? (reasoning["default_mode"] as? String)
        )?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let defaultLevel: String? = {
            guard let rawDefault, !rawDefault.isEmpty else { return nil }
            if rawDefault == offEffort || offTokens.contains(rawDefault) { return "none" }
            return rawDefault
        }()
        let explicitDisabling = reasoning["supports_disabling"] as? Bool
        let isLevelsNoOff =
            reasoning["supported_reasoning_efforts"] == nil
            && reasoning["levels"] != nil
            && offEffort == nil
        let isMuseGlimmerParser = (reasoning["parser"] as? String)?.lowercased() == "muse_glimmer"
        let supportsDisabling: Bool? =
            explicitDisabling ?? ((isLevelsNoOff || isMuseGlimmerParser) ? false : nil)
        let rawTemplateKey = (
            (reasoning["reasoning_effort_template_key"] as? String)
            ?? (reasoning["template_key"] as? String)
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        let templateKey = (rawTemplateKey?.isEmpty == false ? rawTemplateKey : nil) ?? "reasoning_effort"

        // When the bundle declares an explicit `off_effort` (e.g. Qwen4's `off_effort: "off"`),
        // an explicit `supports_disabling: false`, or a non-default template key, emit an exact
        // `.modeKwargs` table so Off/On dispatch never collides with `enable_thinking` and never
        // synthesizes an unsupported `none` segment.
        if offEffort != nil || supportsDisabling == false || templateKey != "reasoning_effort" {
            var kwargs: [String: [String: ReasoningModeValue]] = [:]
            if supportsDisabling != false {
                if let offEffort {
                    kwargs["none"] = [templateKey: .string(offEffort)]
                } else {
                    kwargs["none"] = ["enable_thinking": .bool(false)]
                }
            }
            for level in levels {
                kwargs[level] = [templateKey: .string(level)]
            }
            return .modeKwargs(levels, defaultLevel: defaultLevel, kwargs: kwargs)
        }
        return .levels(levels, defaultLevel: defaultLevel)
    }

    private static func parsePreserveThinking(_ reasoning: [String: Any]) -> PreserveThinking? {
        guard reasoning["preserve_thinking_supported"] as? Bool == true,
            transportIsChatTemplateKwarg(reasoning, key: "preserve_thinking_transport")
        else {
            return nil
        }
        return PreserveThinking(defaultOn: reasoning["preserve_thinking_default"] as? Bool)
    }

    // MARK: - Template-derived fallback (pure, testable)

    /// Parse the accepted effort set out of a template's own closed-set
    /// guard. Qwen3.8's shape:
    ///
    ///     {%- set resolved_reasoning_effort = reasoning_effort|default('xhigh') %}
    ///     {%- if resolved_reasoning_effort not in ('xhigh', 'medium', 'low') %}
    ///         {{- raise_exception('Unexpected reasoning effort …') }}
    ///
    /// Levels are returned in ascending ladder order (the tuple order in the
    /// raise guard is presentation-arbitrary). Nil when the template never
    /// reads `reasoning_effort` or has no closed-set guard — legacy verbatim
    /// forwarding stays in effect for those.
    static func templateDerivedDeclaration(template: String) -> Declaration? {
        if template.contains("reasoning_strength"), !template.contains("reasoning_effort") {
            let levels = ["low", "medium", "high", "xhigh"]
            var kwargs: [String: [String: ReasoningModeValue]] = [:]
            for level in levels {
                kwargs[level] = ["reasoning_strength": .string(level)]
            }
            return Declaration(
                control: .modeKwargs(levels, defaultLevel: "high", kwargs: kwargs),
                preserveThinking: nil)
        }
        guard template.contains("reasoning_effort") else { return nil }
        let ns = template as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let mapped = effortMapDeclaration(template: template) { return mapped }
        guard
            let setRegex = try? NSRegularExpression(
                pattern: #"reasoning_effort[^\n]{0,160}?not\s+in\s*[\(\[]([^\)\]]*)[\)\]]"#),
            let match = setRegex.firstMatch(in: template, range: full),
            match.numberOfRanges > 1
        else { return nil }
        let tuple = ns.substring(with: match.range(at: 1))
        let tupleNS = tuple as NSString
        guard let quoted = try? NSRegularExpression(pattern: #"['"]([^'"]+)['"]"#) else {
            return nil
        }
        let rawLevels = quoted.matches(
            in: tuple, range: NSRange(location: 0, length: tupleNS.length)
        ).map { tupleNS.substring(with: $0.range(at: 1)).lowercased() }
        let offTokens: Set<String> = ["off", "none", "no_think"]
        let offEffort = rawLevels.first { offTokens.contains($0) }
        var levels = rawLevels.filter { !offTokens.contains($0) }
        guard !levels.isEmpty else { return nil }
        levels.sort { (ladderRank($0) ?? Int.max) < (ladderRank($1) ?? Int.max) }

        var defaultLevel: String? = nil
        if let defaultRegex = try? NSRegularExpression(
            pattern: #"reasoning_effort\s*\|\s*default\(\s*['"]([A-Za-z_]+)['"]"#),
            let dm = defaultRegex.firstMatch(in: template, range: full),
            dm.numberOfRanges > 1
        {
            defaultLevel = ns.substring(with: dm.range(at: 1)).lowercased()
        } else if let elseDefaultRegex = try? NSRegularExpression(
            pattern: #"else\s+['"]([A-Za-z_]+)['"]"#),
            let dm = elseDefaultRegex.firstMatch(in: template, range: full),
            dm.numberOfRanges > 1
        {
            let candidate = ns.substring(with: dm.range(at: 1)).lowercased()
            if levels.contains(candidate) { defaultLevel = candidate }
        }
        let preserve = template.contains("preserve_thinking")
            ? PreserveThinking(defaultOn: nil) : nil
        if let offEffort {
            var kwargs: [String: [String: ReasoningModeValue]] = [
                "none": ["reasoning_effort": .string(offEffort)]
            ]
            for level in levels {
                kwargs[level] = ["reasoning_effort": .string(level)]
            }
            return Declaration(
                control: .modeKwargs(levels, defaultLevel: defaultLevel, kwargs: kwargs),
                preserveThinking: preserve)
        }
        return Declaration(
            control: .levels(levels, defaultLevel: defaultLevel),
            preserveThinking: preserve
        )
    }

    /// Inkling-2 style: a named-level dict the template maps to a scalar effort,
    /// `{%- set effort_map = {"none": 0.0, "minimal": 0.1, …, "max": 0.99} -%}`, with
    /// the unknown-name `raise_exception` keyed on that dict. The levels are its keys on
    /// the app ladder; the default is the key whose value equals the template's numeric
    /// fallback (`… else 0.9`), when one does.
    static func effortMapDeclaration(template: String) -> Declaration? {
        let ns = template as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard
            let mapRegex = try? NSRegularExpression(
                pattern: #"set\s+effort_map\s*=\s*\{([^}]*)\}"#),
            let match = mapRegex.firstMatch(in: template, range: full), match.numberOfRanges > 1,
            let pairRegex = try? NSRegularExpression(
                pattern: #"['"]([A-Za-z_]+)['"]\s*:\s*([0-9.]+)"#)
        else { return nil }
        let body = ns.substring(with: match.range(at: 1)) as NSString
        var values: [(String, Double)] = []
        for m in pairRegex.matches(in: body as String, range: NSRange(location: 0, length: body.length)) {
            guard let v = Double(body.substring(with: m.range(at: 2))) else { continue }
            values.append((body.substring(with: m.range(at: 1)).lowercased(), v))
        }
        var levels = values.map(\.0).filter { ladderRank($0) != nil }
        guard !levels.isEmpty else { return nil }
        levels.sort { (ladderRank($0) ?? Int.max) < (ladderRank($1) ?? Int.max) }
        var defaultLevel: String? = nil
        if let fallbackRegex = try? NSRegularExpression(
            pattern: #"reasoning_effort\s+is\s+not\s+none\s+else\s+([0-9.]+)"#),
            let fm = fallbackRegex.firstMatch(in: template, range: full), fm.numberOfRanges > 1,
            let fallback = Double(ns.substring(with: fm.range(at: 1)))
        {
            defaultLevel = values.first { $0.1 == fallback && levels.contains($0.0) }?.0
        }
        let preserve = template.contains("preserve_thinking") ? PreserveThinking(defaultOn: nil) : nil
        // A `none` key is the template's own Off: offer it as the Off rail, sending the kwarg verbatim.
        if values.contains(where: { $0.0 == "none" }) {
            var kwargs: [String: [String: ReasoningModeValue]] = ["none": ["reasoning_effort": .string("none")]]
            for level in levels { kwargs[level] = ["reasoning_effort": .string(level)] }
            return Declaration(
                control: .modeKwargs(levels, defaultLevel: defaultLevel, kwargs: kwargs),
                preserveThinking: preserve)
        }
        return Declaration(
            control: .levels(levels, defaultLevel: defaultLevel), preserveThinking: preserve)
    }

    // MARK: - Snapping

    /// Canonical ascending effort ladder across every convention the app
    /// meets (OpenAI o-series/GPT-5.x, Codex `ultra`, local families).
    private static let ladder = ["minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    private static func ladderRank(_ level: String) -> Int? {
        ladder.firstIndex(of: level)
    }

    /// Snap a requested effort onto a declared level set: exact matches pass
    /// through; known ladder values move to the nearest declared level with
    /// ties resolved UPWARD (a user who asked for `high` on a
    /// low/medium/xhigh model wanted more than medium). Unknown strings
    /// return nil — the caller forwards them verbatim so the template's own
    /// `raise_exception` (which names the valid set) surfaces instead of a
    /// silent coerce, matching the DSV4 policy of never rewriting an
    /// explicit invalid choice into a different valid one.
    static func snapped(
        _ requested: String, ontoLevels levels: [String], defaultLevel: String?
    ) -> String? {
        var canonical = requested.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if canonical == "highest" { canonical = "xhigh" }
        if levels.contains(canonical) { return canonical }
        guard let want = ladderRank(canonical) else { return nil }
        let ranked = levels.compactMap { level in
            ladderRank(level).map { (level: level, rank: $0) }
        }
        guard
            let best = ranked.min(by: { a, b in
                let da = abs(a.rank - want)
                let db = abs(b.rank - want)
                return da != db ? da < db : a.rank > b.rank
            })
        else {
            return defaultLevel
        }
        return best.level
    }

    // MARK: - UI bridge

    /// Bundle-declared levels as the same capability shape the remote
    /// catalogs use, so the picker/segment/normalization pipeline needs no
    /// second code path. Legacy level contracts support enable_thinking;
    /// native kwarg contracts expose Off only when their kwargs declare it.
    static func capabilities(forModelId modelId: String) -> ModelReasoningCapabilities? {
        let levels: [String]
        let defaultLevel: String?
        let supportsOff: Bool
        switch control(forModelId: modelId) {
        case .levels(let declared, let declaredDefault)?:
            levels = declared
            defaultLevel = declaredDefault
            supportsOff = true
        case .modeKwargs(let declared, let declaredDefault, let kwargs)?:
            levels = declared
            defaultLevel = declaredDefault
            supportsOff = kwargs["none"] != nil
        default:
            return nil
        }
        var ids = levels
        if supportsOff, !ids.contains("none") { ids.insert("none", at: 0) }
        return ModelReasoningCapabilities(
            levels: ids.map { ModelReasoningCapabilities.Level(id: $0) },
            defaultLevelId: defaultLevel
        )
    }
}
