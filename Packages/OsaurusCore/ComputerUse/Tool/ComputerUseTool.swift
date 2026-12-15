//
//  ComputerUseTool.swift
//  OsaurusCore — Computer Use
//
//  The single model-facing entry point for the Computer Use feature. The
//  parent agent calls `computer_use(goal:)` once; this thin tool parses the
//  arguments and hands a `ComputerUseKind` to the shared `SubagentSession`
//  host, which runs the nested perceive→decide→gate→act→verify loop and
//  returns a single summary. The inner agent_action steps never leak into the
//  parent transcript — they surface only through the shared `SubagentFeed`
//  rendered in the chat row.
//
//  Gating: registered as a built-in so the runtime can execute it and
//  ChatView can intercept its feed, but the system prompt composer strips
//  it authoritatively unless the agent set `computerUseEnabled` (custom
//  agents only). Conforms to `PermissionedTool` so execution preflights
//  Accessibility before the loop runs and fails cleanly otherwise.
//

import Foundation

/// `computer_use` — drive a macOS app to accomplish a natural-language goal.
final class ComputerUseTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    static let toolName = "computer_use"

    let name = ComputerUseTool.toolName

    let description =
        "Operate a macOS app on the user's behalf to accomplish a goal, working primarily from the "
        + "on-screen accessibility tree and falling back to a screenshot only when an element can't be "
        + "resolved. Describe the WHOLE task in `goal` as one instruction — "
        + "preserve the user's requested scope exactly: do not add saving, closing, sending, formatting, "
        + "or any other follow-up action the user did not request. "
        + "this runs a self-contained subagent that perceives the screen, clicks, types, and "
        + "verifies each step on its own, then returns a summary. Reads and navigation happen "
        + "automatically; edits and anything consequential pause for the user to approve. Use this "
        + "for desktop UI automation (filling a form, navigating an app, extracting on-screen text), "
        + "NOT for shell, files, or web requests — those have dedicated tools. "
        + "If a result has `partial: true`, the run ran out of steps or time: call this tool again with a "
        + "goal covering only the remaining work, starting from where it ended (see `completed` and "
        + "`current_window`); do not restart the original goal."

    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "goal": .object([
                "type": .string("string"),
                "description": .string(
                    "The complete task to accomplish, in plain language, naming the app when it matters. "
                        + "Do not expand the task with unrequested side effects such as saving or closing. "
                        + "Example: \"In System Settings, turn on Night Shift from sunset to sunrise.\""
                ),
            ]),
            "app": .object([
                "type": .string("string"),
                "description": .string(
                    "The app to work in, by name or bundle id (e.g. \"Calculator\", \"com.apple.Safari\"). "
                        + "Set it whenever the task names or implies an app: it is opened in the background "
                        + "and targeted. Without it, the user is asked before the frontmost app is taken over."
                ),
            ]),
            "max_steps": .object([
                "type": .string("integer"),
                "description": .string(
                    "Optional cap on the number of perceive→act cycles for this run. The default and the "
                        + "maximum is the user's Max Steps per Run setting; a larger value is lowered to it. "
                        + "Set it only to stop a short task early."
                ),
            ]),
        ]),
        "required": .array([.string("goal")]),
    ])

    // Accessibility is the floor for the PR1 ax-mode loop. Screen Recording is
    // only needed once SOM/Vision capture tiers ship (PR3); it is surfaced in
    // the Computer Use settings panel but not required to start an ax run.
    let requirements: [String] = [SystemPermission.accessibility.rawValue]

    // `.auto`: the per-action gate (HardwiredGate + confirm overlay) is the
    // real consent surface, so we don't stack a per-call approval card on top.
    // The permission gate still preflights Accessibility and fails cleanly
    // (kind `.unavailable`) when it's missing.
    let defaultPermissionPolicy: ToolPermissionPolicy = .auto

    // The loop drives a real app over many model turns; like `shell_run` it has
    // no usable wall-clock budget, so it opts out of the registry's 120s race
    // and relies on its own `RunLimits` + the user's stop control instead.
    var bypassRegistryTimeout: Bool { true }

    init() {}

    /// Whether the active model can accept image input — gates whether the loop
    /// may ever escalate to attaching a screenshot. Local bundles are checked via
    /// the media-capability heuristic + VLM bundle detection; remote models trust
    /// the router's advertised vision capability, or the input modalities their
    /// provider's `/v1/models` declares.
    @MainActor
    static func modelAcceptsImages(_ modelId: String) -> Bool {
        let id = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty || id.caseInsensitiveCompare("foundation") == .orderedSame { return false }
        if ModelMediaCapabilities.from(modelId: id).supportsImage { return true }
        if ModelManager.findInstalledModel(named: id) != nil {
            return VLMDetection.isVLM(modelId: id)
        }
        let unprefixed = id.split(separator: "/").dropFirst().joined(separator: "/")
        if let meta = RemoteProviderManager.shared.osaurusRouterMetadata(for: unprefixed) {
            return meta.supportsVision
        }
        return RemoteProviderManager.shared.declaredInputModalities(forModel: id)?.contains("image") ?? false
    }

    /// A short, model-facing description of the active autonomy stance, injected
    /// into the loop's system prompt so the model can anticipate what auto-runs
    /// vs. confirms vs. blocks instead of discovering it by trial and error.
    static func policySummary(policy: AutonomyPolicy, ceiling: AutonomyCeiling?) -> String {
        var parts: [String] = ["\(policy.globalPreset.displayLabel) — \(policy.globalPreset.detail)"]
        if let allowlist = policy.allowlist, !allowlist.isEmpty {
            parts.append("Only these apps may be used: \(allowlist.joined(separator: ", ")).")
        }
        if let ceiling, !ceiling.isEmpty, let preset = ceiling.matchingPreset {
            parts.append("This agent is capped at \(preset.displayLabel).")
        }
        return parts.joined(separator: " ")
    }

    /// Stable, low-cardinality token for the run outcome (telemetry only).
    static func outcomeToken(_ outcome: RunOutcome) -> String {
        switch outcome {
        case .done: return "done"
        case .gaveUp: return "gave_up"
        case .deadEnd: return "dead_end"
        case .stepCapReached: return "step_cap"
        case .interrupted: return "interrupted"
        case .declined: return "declined"
        case .failed: return "failed"
        }
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let goalReq = requireString(
            args,
            "goal",
            expected: "the complete task to accomplish, in plain language",
            tool: name
        )
        guard case .value(let rawGoal) = goalReq else { return goalReq.failureEnvelope ?? "" }
        let goal = Self.authoritativeGoal(
            modelGoal: rawGoal,
            userRequest: ChatExecutionContext.currentUserRequest
        )
        guard !goal.isEmpty else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "`goal` must be a non-empty instruction.",
                field: "goal",
                expected: "non-empty task description",
                tool: name
            )
        }

        var app: String? = nil
        if let raw = args["app"], !(raw is NSNull) {
            guard let appName = raw as? String else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`app` must be a string.",
                    field: "app",
                    expected: "app name or bundle id",
                    tool: name
                )
            }
            let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
            app = trimmed.isEmpty ? nil : trimmed
        }

        // Limits: the user's Max Steps per Run, lowered (never raised) by an
        // explicit `max_steps`.
        let userLimit = await MainActor.run { ComputerUsePolicyStore.load().maxStepsPerRun }
        var limits = RunLimits(maxSteps: DelegatedStepLimit.effective(requested: nil, userLimit: userLimit))
        if let raw = args["max_steps"], !(raw is NSNull) {
            if let n = coerceInt(raw) {
                limits = RunLimits(maxSteps: DelegatedStepLimit.effective(requested: n, userLimit: userLimit))
            } else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`max_steps` must be an integer.",
                    field: "max_steps",
                    expected: "integer step cap",
                    tool: name
                )
            }
        }

        // Model resolution, the per-action gate + confirm overlay, the live
        // feed, the interrupt token, and the compact result all run through the
        // shared `SubagentSession` host via `ComputerUseKind`.
        let kind = ComputerUseKind(goal: goal, app: app, limits: limits)
        let envelope = await SubagentSession.run(kind, tool: name)
        // Funnel: a run that reached the loop already emitted its own
        // `computer_use_run`. Anything else that came back as a failure was a
        // pre-loop refusal, which used to vanish from telemetry entirely.
        if !kind.loopStarted, ToolEnvelope.isError(envelope) {
            let stage = kind.refusalStage ?? Self.refusalStage(fromEnvelope: envelope)
            await MainActor.run { FeatureTelemetry.computerUseRefused(stage: stage) }
        }
        return envelope
    }

    /// Attribute a host-level pre-loop failure envelope (recursion guard,
    /// admission timeout, RAM-safety verdict, cancellation) to its funnel
    /// stage. Reads only the structured envelope fields the host sets — never
    /// prose — so the token stays stable across message edits.
    static func refusalStage(fromEnvelope envelope: String) -> ComputerUseRefusalStage {
        guard let data = envelope.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .other }
        if dict["recursion"] as? Bool == true { return .recursion }
        if let admission = dict["admission"] as? String {
            if admission == "timeout" { return .admissionTimeout }
            if admission == "stable_memory_refusal" { return .ramSafety }
        }
        if dict["cancelled"] as? Bool == true { return .cancelled }
        if let kind = dict["kind"] as? String, kind == ToolEnvelope.Kind.userDenied.rawValue {
            return .cancelled
        }
        return .other
    }

    /// Preserve the exact user wording only for the narrowly parsed old/new
    /// replacement contract. That prevents a parent from adding an unrequested
    /// save to the reproduced TextEdit task without discarding useful context
    /// resolution for ordinary/anaphoric turns such as “yes, do it”.
    /// Programmatic callers without a published turn keep the explicit `goal`.
    static func authoritativeGoal(modelGoal: String, userRequest: String?) -> String {
        let goal = modelGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = userRequest?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !request.isEmpty else { return goal }
        return ComputerUseGoalAuthority.authoritativeReplacementTask(
            parentTask: goal,
            latestUserTask: request
        )
    }
}

extension VisionContext {
    /// The vision posture of a run on `modelId`: image support, local vs
    /// remote, the user's cloud-vision consent and scrub mode, and the
    /// grounding profile (or the calibration it still needs). A local bundle
    /// also gets the frame budget from its preprocessor config.
    @MainActor
    public static func resolved(for modelId: String) -> VisionContext {
        let acceptsImages = ComputerUseTool.modelAcceptsImages(modelId)
        guard let localModel = ModelManager.findInstalledMLXModel(named: modelId) else {
            var grounding: GroundingProfile? = .providerPixels
            var pending: GroundingCalibrationKey? = nil
            if acceptsImages {
                switch GroundingProfileResolver.resolveHosted(modelId: modelId, budget: .standard) {
                case .resolved(let profile): grounding = profile
                case .marksOnly: grounding = nil
                case .needsCalibration(let key):
                    grounding = nil
                    pending = key
                }
            }
            return VisionContext(
                modelAcceptsImages: acceptsImages,
                modelIsLocal: false,
                cloudConsent: CloudVisionConsent.shared.isGranted,
                cloudScrubMode: CloudVisionConsent.shared.scrubMode,
                grounding: grounding,
                pendingCalibration: pending
            )
        }
        let budget = FrameBudget.resolve(modelDirectory: localModel.localDirectory)
        var grounding: GroundingProfile? = nil
        var pending: GroundingCalibrationKey? = nil
        if acceptsImages {
            switch GroundingProfileResolver.resolve(
                modelId: modelId, directory: localModel.localDirectory, budget: budget
            ) {
            case .resolved(let profile): grounding = profile
            case .marksOnly: break
            case .needsCalibration(let key): pending = key
            }
        }
        return VisionContext(
            modelAcceptsImages: acceptsImages,
            modelIsLocal: true,
            cloudConsent: CloudVisionConsent.shared.isGranted,
            cloudScrubMode: CloudVisionConsent.shared.scrubMode,
            frameBudget: budget,
            grounding: grounding,
            pendingCalibration: pending
        )
    }
}
