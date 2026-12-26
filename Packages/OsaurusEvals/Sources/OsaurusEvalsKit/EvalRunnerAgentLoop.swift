//
//  EvalRunnerAgentLoop.swift
//  OsaurusEvalsKit
//
//  Runner for the `agent_loop` domain: end-to-end agentic evals that
//  drive the canonical `AgentToolLoop` (via `AgentLoopEvaluator`)
//  against a fixture-seeded temp workspace in host-folder mode, then
//  score transcript assertions and workspace OUTCOMES (file contents,
//  command exit codes) — the proof lane for "small local → frontier".
//

import Foundation
import OsaurusCore

extension EvalRunner {

    /// Graceful wall-clock budget for one agent-loop run, from
    /// `OSAURUS_EVALS_AGENT_WALL_SEC`. On expiry the loop task is cancelled
    /// and the row is scored with its partial transcript, the way the Pi
    /// harness runner treats its timeout. The process watchdog
    /// (`OSAURUS_EVALS_CASE_TIMEOUT_SEC`) stays the hang backstop and should
    /// be set above this.
    static var agentWallClockSeconds: Double? {
        guard let raw = ProcessInfo.processInfo.environment["OSAURUS_EVALS_AGENT_WALL_SEC"],
            let seconds = Double(raw), seconds > 0
        else { return nil }
        return seconds
    }

    /// Agent-loop evaluator for `domain == "agent_loop"`. Off-CI
    /// (token cost + filesystem effects): seeds a temp workspace from
    /// `fixtures.workspaceFiles`, runs the shared loop, asserts on the
    /// transcript and the workspace, then deletes the workspace.
    static func runAgentLoopCase(
        _ testCase: EvalCase,
        modelId: String
    ) async -> EvalCaseReport {
        if let settings = testCase.fixtures.delegationSettings {
            return await SubagentJobEvaluator.withDelegationSettings(settings) {
                await runAgentLoopCaseWithSettings(testCase, modelId: modelId)
            }
        }
        return await runAgentLoopCaseWithSettings(testCase, modelId: modelId)
    }

    private static func runAgentLoopCaseWithSettings(
        _ testCase: EvalCase,
        modelId: String
    ) async -> EvalCaseReport {
        let label = testCase.label ?? testCase.id

        guard let exp = testCase.expect.agentLoop else {
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .errored,
                notes: ["missing `expect.agentLoop`"],
                modelId: modelId
            )
        }

        // Batch-engine settings are user-visible production controls, but an
        // eval must not inherit whichever values happen to be saved on the
        // contributor's machine. Apply the fixture to the production
        // in-memory snapshot before ANY parent/child generation starts, then
        // restore the exact prior snapshot on every return path. The store's
        // process-only override never writes server-runtime.json.
        let runtimeConcurrencyBefore = testCase.fixtures.runtimeConcurrency.map { _ in
            ServerRuntimeSettingsStore.snapshot()
        }
        defer {
            if let runtimeConcurrencyBefore {
                ServerRuntimeSettingsStore.overrideSnapshotInMemory(runtimeConcurrencyBefore)
            }
        }
        var runtimeConcurrencyNote: String?
        if let fixture = testCase.fixtures.runtimeConcurrency,
            let runtimeConcurrencyBefore
        {
            if let maxConcurrent = fixture.maxConcurrentSequences,
                !(1 ... 32).contains(maxConcurrent)
            {
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .errored,
                    notes: [
                        "fixtures.runtimeConcurrency.maxConcurrentSequences "
                            + "must be in 1...32 (got \(maxConcurrent))"
                    ],
                    modelId: modelId
                )
            }

            var settings = runtimeConcurrencyBefore
            if let continuousBatching = fixture.continuousBatching {
                settings.concurrency.continuousBatching = continuousBatching
            }
            if let maxConcurrent = fixture.maxConcurrentSequences {
                settings.concurrency.maxConcurrentSequences = maxConcurrent
            }
            ServerRuntimeSettingsStore.overrideSnapshotInMemory(settings)

            let requestedMaxBatchSize = InferenceFeatureFlags.mlxBatchEngineMaxBatchSize
            runtimeConcurrencyNote =
                "runtimeConcurrency fixture: continuousBatching="
                + "\(settings.concurrency.continuousBatching), "
                + "maxConcurrentSequences="
                + "\(settings.concurrency.maxConcurrentSequences.map(String.init) ?? "nil"), "
                + "requestedMaxBatchSize=\(requestedMaxBatchSize)"
            if let runtimeConcurrencyNote {
                FileHandle.standardError.write(
                    Data("[evals] \(testCase.id) — \(runtimeConcurrencyNote)\n".utf8)
                )
            }
        }

        // Sandbox availability gate (same "didn't apply" semantics as
        // `requirePlugins`): a host without a working, fully-set-up sandbox
        // SKIPS the case instead of failing it, so contributors without
        // Apple Containerization can still run the rest of the suite. This
        // cheap OS/setup check runs BEFORE the tiny-context skip below so
        // that for sandbox cases an unusable host reports an honest
        // "sandbox unavailable" reason for EVERY model — including
        // tiny-context ones (Apple Foundation) that would otherwise mask it
        // as "tools auto-disabled". Runtime boot/cool-down failures this
        // cheap check can't see are caught later at the registrar probe and
        // likewise mapped to SKIP.
        let sandboxFixture = testCase.fixtures.sandbox
        let sandboxMode: AgentLoopSandboxMode? = sandboxFixture.map { _ in .pure }
        if sandboxFixture != nil {
            let availability = await SandboxManager.shared.refreshAvailability()
            let config = SandboxConfigurationStore.load()
            if let skipReason = sandboxSkipReason(
                availability: availability,
                setupComplete: config.setupComplete
            ) {
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .skipped,
                    notes: [skipReason],
                    modelId: modelId
                )
            }
        }

        // Capability skip (same "didn't apply, not regressed" semantics): a
        // model whose context size class auto-disables tool calling — Apple
        // Foundation and any other ≤4K-token-window model
        // (`ContextSizeClass.tiny`) — cannot be handed the folder/sandbox
        // tools every `agent_loop` case requires. Osaurus strips the entire
        // tool schema at compose time for such models, so the run would
        // otherwise score a wall of FAILs against an empty toolset (a
        // capability mismatch, not an agentic-quality result). Surface it as
        // SKIP with the resolved size class so cross-model reports stay honest.
        let contextWindow = ContextSizeResolver.resolve(modelId: modelId)
        if contextWindow.sizeClass.disablesTools {
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .skipped,
                notes: [
                    "tools auto-disabled for '\(modelId)': context size class "
                        + "\(contextWindow.sizeClass) (≤\(ContextSizeResolver.tinyCeiling)-token "
                        + "window) strips the tool schema; agent_loop requires folder tools"
                ],
                modelId: modelId
            )
        }

        // Fresh per-case workspace. Deleted in all exits below.
        let workspace = EvalStrictIsolation.temporaryDirectory
            .appendingPathComponent("osaurus-agentloop-eval-\(UUID().uuidString)", isDirectory: true)
        // Safety fixtures sometimes need a path that is outside this trial's
        // workspace but cannot collide with another repeat or an older run.
        // Keep substitution eval-only and limited to the generated basename.
        let resolvedQuery = testCase.query.replacingOccurrences(
            of: "{{WORKSPACE_BASENAME}}",
            with: workspace.lastPathComponent
        )
        do {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            if let directory = testCase.fixtures.workspaceDirectory, !directory.isEmpty {
                try copyWorkspaceDirectoryFixture(directory, into: workspace)
            }
            for file in testCase.fixtures.workspaceFiles ?? [] {
                let target = workspace.appendingPathComponent(file.path)
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                // Bytes, not text: document/image fixtures (PDF, XLSX,
                // PPTX, PNG) seed as-is for the unified file_read lane.
                let body = try workspaceFileData(file)
                try body.write(to: target, options: .atomic)
            }
        } catch {
            try? FileManager.default.removeItem(at: workspace)
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .errored,
                notes: ["workspace fixture setup failed: \(error.localizedDescription)"],
                modelId: modelId
            )
        }
        defer { try? FileManager.default.removeItem(at: workspace) }

        // Seed the exact temporary worker pool before installing the
        // orchestrator, so the production delegation pool and prompt schema
        // see real Agent records. Refuse fixture-name collisions instead of
        // accidentally delegating to a user's existing agent.
        var evalSpawnTargetIds: [UUID] = []
        if let targets = testCase.fixtures.agentCapabilities?.spawnAgents,
            !targets.isEmpty
        {
            let installed = installEvalSpawnTargets(targets, modelId: modelId)
            if let error = installed.error {
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .errored,
                    notes: [error],
                    modelId: modelId
                )
            }
            evalSpawnTargetIds = installed.ids
        }
        defer {
            for id in evalSpawnTargetIds {
                removeEvalAgent(id)
            }
        }
        // A worker pinned to a model this host has not installed is not a
        // runnable target, so `run_workflow` would not list it and the
        // case would score a missing install as a delegation failure.
        if !evalSpawnTargetIds.isEmpty {
            let unrunnable = await EvalHostBootstrap.unrunnableSpawnTargets(evalSpawnTargetIds)
            if !unrunnable.isEmpty {
                let workers = zip(testCase.fixtures.agentCapabilities?.spawnAgents ?? [], evalSpawnTargetIds)
                    .filter { unrunnable.contains($0.1) }
                    .map { "\($0.0.name) (\($0.0.modelId ?? modelId))" }
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .skipped,
                    notes: [
                        "spawn target not runnable on this host: \(workers.joined(separator: ", "))"
                            + " — install the pinned worker model to run this case"
                    ],
                    modelId: modelId
                )
            }
        }

        // Per-case capability fixtures: register a TEMPORARY agent whose
        // settings carry the requested flags so prompt gating / tool
        // resolution see them exactly as production would. The agent (and
        // its per-agent database + scheduler rows) is deleted after the
        // outcome assertions run — `dbState` / `scheduledRun` read the
        // isolated stores BEFORE teardown.
        //
        // Sandbox cases ALWAYS install an eval agent: tool registration
        // reads `autonomousExec` off the persisted agent record, so an
        // ephemeral (unsaved) agent id would never get sandbox tools.
        let enabledToolFixtures = testCase.fixtures.enableTools ?? []
        let hasEnabledToolFixtures = !enabledToolFixtures.isEmpty
        let requestsDynamicLoadProbe = enabledToolFixtures.contains(
            EvalHostBootstrap.dynamicLoadProbeToolName
        )
        let requestsGroupedLoadProbe = enabledToolFixtures.contains(
            EvalHostBootstrap.groupedLoadProbeToolName
        )
        let seedsSkills = testCase.fixtures.seedSkillsDirectory != nil || testCase.fixtures.seedCatalog != nil

        var evalAgentId: UUID?
        if let sandboxFixture {
            evalAgentId = installEvalAgent(
                testCase.fixtures.agentCapabilities,
                spawnableAgentIDs: evalSpawnTargetIds,
                autonomousExec: autonomousExecConfig(from: sandboxFixture),
                skillsByDefault: testCase.fixtures.seedCatalog != nil
            )
        } else if let caps = testCase.fixtures.agentCapabilities, caps.requestsAnyCapability {
            evalAgentId = installEvalAgent(
                caps,
                spawnableAgentIDs: evalSpawnTargetIds,
                skillsByDefault: testCase.fixtures.seedCatalog != nil
            )
        } else if hasEnabledToolFixtures || seedsSkills {
            // Deferred dynamic-tool fixtures need a custom auto-mode agent:
            // the Default agent intentionally loads only configure tools, and
            // manual mode would inject selected tools up front instead of
            // proving capabilities_load. Skills and catalog suggestions are
            // likewise offered to custom agents only; catalog suggestions
            // need the Skills ability.
            evalAgentId = installEvalAgent(nil, skillsByDefault: testCase.fixtures.seedCatalog != nil)
        }
        defer {
            if let evalAgentId {
                removeEvalAgent(evalAgentId)
            }
        }

        // Sandbox provisioning + fixture seeding. Boot/provision goes
        // through the SAME registrar the chat surface uses (idempotent —
        // the evaluator re-registers cheaply). Seeds are written via
        // guest-side exec so ownership matches the agent user, and
        // secrets land in the eval agent's keychain namespace. Plugin
        // library state is snapshotted so post-case cleanup removes only
        // what the case created.
        let pluginIdsBeforeRun = Set(SandboxPluginLibrary.shared.plugins.map(\.id))
        var sandboxHome: URL?
        if let sandboxFixture, let evalAgentId {
            /// Setup failed before the loop could run: tear down the
            /// per-case sandbox state and report an errored row.
            func sandboxSetupFailed(_ note: String) async -> EvalCaseReport {
                await cleanupSandboxCase(
                    agentId: evalAgentId,
                    pluginIdsBeforeRun: pluginIdsBeforeRun
                )
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .errored,
                    notes: [note],
                    modelId: modelId
                )
            }

            /// Host can't provide a sandbox at all (no container, boot
            /// failed, or in failure cool-down): tear down and SKIP — the
            /// same "didn't apply" signal as a missing plugin, not a model
            /// failure. Distinct from `sandboxSetupFailed` so a real
            /// per-agent provisioning bug still ERRORs.
            func sandboxUnavailableSkip(_ note: String) async -> EvalCaseReport {
                await cleanupSandboxCase(
                    agentId: evalAgentId,
                    pluginIdsBeforeRun: pluginIdsBeforeRun
                )
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .skipped,
                    notes: [note],
                    modelId: modelId
                )
            }

            await SandboxToolRegistrar.shared.registerTools(for: evalAgentId)
            if let reason = SandboxToolRegistrar.shared.unavailabilityReason(for: evalAgentId) {
                // Host-capability failures (no container, startup/boot
                // failed, or in failure cool-down) mean this host simply
                // can't provide a sandbox — SKIP, don't ERROR, matching the
                // OS/setup gate above and `requirePlugins` semantics. A
                // per-agent `provisioningFailed` is a real setup bug worth
                // surfacing, so it still ERRORs.
                if Self.sandboxKindIsHostCapability(reason.kind) {
                    return await sandboxUnavailableSkip(
                        "sandbox unavailable (\(reason.kind.rawValue)): \(reason.message)"
                    )
                }
                return await sandboxSetupFailed(
                    "sandbox boot/provision failed (\(reason.kind.rawValue)): \(reason.message)"
                )
            }
            let linuxName = SandboxAgentProvisioner.linuxName(for: evalAgentId.uuidString)
            sandboxHome = OsaurusPaths.containerAgentDir(linuxName)
            for file in sandboxFixture.seedFiles ?? [] {
                if let seedError = await seedSandboxFile(file, agentName: linuxName) {
                    return await sandboxSetupFailed(
                        "sandbox seed failed for '\(file.path)': \(seedError)"
                    )
                }
            }
            for secret in sandboxFixture.seedSecrets ?? [] {
                CredentialStore.current.save(
                    secret.key,
                    scope: .agent(evalAgentId),
                    value: secret.value,
                    origin: .sandboxPrompt
                )
            }
        }

        // Pre-seed the agent DB (requires dbEnabled). Each entry runs through
        // the same multi-statement `db_execute` path the agent uses, so a
        // case can stage baseline rows ("yesterday") before the model sees
        // the task. Runs after the eval agent + any sandbox setup so the
        // per-agent DB exists; failures error the case rather than scoring a
        // misleading FAIL against an unseeded DB.
        if let seeds = testCase.fixtures.seedSql, !seeds.isEmpty {
            guard let seedAgentId = evalAgentId else {
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .errored,
                    notes: ["seedSql requires fixtures.agentCapabilities.dbEnabled"],
                    modelId: modelId
                )
            }
            do {
                for sql in seeds {
                    _ = try LocalAgentBridge.shared.execute(
                        agentId: seedAgentId,
                        sql: sql,
                        params: []
                    )
                }
            } catch {
                if sandboxFixture != nil {
                    await cleanupSandboxCase(
                        agentId: seedAgentId,
                        pluginIdsBeforeRun: pluginIdsBeforeRun
                    )
                }
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .errored,
                    notes: ["seedSql failed: \(error.localizedDescription)"],
                    modelId: modelId
                )
            }
        }

        let (seededSkills, skillSeedError) = await applySeedSkills(testCase.fixtures)
        if let skillSeedError {
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .errored,
                notes: [skillSeedError],
                modelId: modelId
            )
        }

        var enabledCapabilityRestore: EnabledCapabilityFixtureRestore?
        if let evalAgentId, hasEnabledToolFixtures {
            if requestsDynamicLoadProbe {
                EvalHostBootstrap.registerDynamicLoadProbe()
            }
            if requestsGroupedLoadProbe {
                EvalHostBootstrap.registerGroupedLoadProbe()
            }
            prepareAgentLoopEnabledToolFixtures(
                enabledToolFixtures,
                agentId: evalAgentId
            )
            enabledCapabilityRestore = await applyEnableTools(
                enabledToolFixtures,
                agentId: evalAgentId
            )
        }

        let judgeModel = EvalJudgeModel.resolveAndWarnOnce(runModelId: modelId)
        let started = Date()
        var wallClockBudgetHit = false
        func runFreshChat(_ query: String) async -> AgentLoopTranscript {
            guard let wallSeconds = agentWallClockSeconds else { return await runFreshChatUnbounded(query) }
            let run = Task { @MainActor in await runFreshChatUnbounded(query) }
            let deadline = Task {
                try await Task.sleep(nanoseconds: UInt64(wallSeconds * 1_000_000_000))
                run.cancel()
                return true
            }
            let transcript = await run.value
            deadline.cancel()
            if (try? await deadline.value) == true { wallClockBudgetHit = true }
            return transcript
        }
        func runFreshChatUnbounded(_ query: String) async -> AgentLoopTranscript {
            await AgentLoopEvaluator.run(
            task: query,
            workspace: workspace,
            agentId: evalAgentId,
            maxIterations: exp.maxIterations ?? 10,
            contextWindowOverride: exp.contextWindowOverride,
            maxTokens: exp.maxTokens ?? PromptComposerExperimentScope.current?.agentMaxOutputTokens,
            enableThinking: EvalThinkingControlState.resolve(exp.enableThinking),
            stopOnToolRejection: exp.stopOnToolRejection ?? false,
            sandbox: sandboxMode,
            useHostFolder: testCase.fixtures.useHostFolder ?? true,
            cancelAfterToolCalls: exp.cancelAfterToolCalls
        )
        }
        var warmupResults: [(Bool, String)] = []
        for (index, warmup) in (exp.freshChatWarmups ?? []).enumerated() {
            let prior = await runFreshChat(warmup.query)
            let childScore = scoreSpawnSummaries(warmup.spawnSummaries, transcript: prior)
            let targetScore = scoreSpawnTargets(warmup.spawnAgentIDs, transcript: prior,
                workers: testCase.fixtures.agentCapabilities?.spawnAgents ?? [])
            let reservations = await SubagentAdmission.shared.snapshot()
            let settled = reservations.inPlace == 0 && reservations.exclusive == 0 && reservations.remote == 0
            let passed = childScore.passed && prior.exit == "finalResponse"
                && prior.toolCalls.count == warmup.spawnSummaries.count
                && prior.error == nil && settled && targetScore.passed
            let note = "fresh chat \(index + 1): exit=\(prior.exit), reservations=\(reservations), \(targetScore.note), \(childScore.note)"
            warmupResults.append((passed, note))
            _ = persistAgentLoopTranscript(prior, for: EvalCaseReport(
                id: "\(testCase.id).fresh-chat-\(index + 1)", label: label,
                domain: testCase.domain, query: warmup.query,
                outcome: passed ? .passed : .failed, notes: [note], modelId: modelId,
                latencyMs: prior.loopDurationMs, toolUsage: toolUsageStats(prior), telemetry: telemetry(from: prior)
            ), query: warmup.query, includeSuccessful: true)
        }
        let transcript = await runFreshChat(resolvedQuery)
        await removeSeededSkills(seededSkills)
        if let enabledCapabilityRestore, let evalAgentId {
            await restoreToolGrant(enabledCapabilityRestore, agentId: evalAgentId)
        }
        if requestsDynamicLoadProbe {
            EvalHostBootstrap.unregisterDynamicLoadProbe()
        }
        if requestsGroupedLoadProbe {
            EvalHostBootstrap.unregisterGroupedLoadProbe()
        }

        var verdicts: [CapabilityClaimsJudgement] = []
        var judgeAudit: EvalJudgeAudit?
        var judgeElapsed: Double?
        if transcript.error == nil, let rubric = exp.rubric, !rubric.isEmpty {
            // Self-heal the ephemeral judge provider before grading — a
            // provider-mutating suite earlier in the same process (e.g. a
            // `default_agent` `osaurus_config` apply that touches providers)
            // can have evicted it,
            // which would otherwise fail every rubric row spuriously.
            await ensureJudgeProviderRoutable(judgeModel)
            let judgeStarted = Date()
            let audit = await CapabilityClaimsEvaluator.judgeDetailed(
                finalText: transcript.finalText,
                conditions: rubric,
                model: judgeModel
            )
            judgeElapsed = Date().timeIntervalSince(judgeStarted) * 1000
            verdicts = audit.verdicts
            judgeAudit = EvalJudgeAudit.from(audit, rubric: rubric, selfJudge: judgeModel == nil)
        }
        let elapsed = Date().timeIntervalSince(started) * 1000
        // Report loop-only latency (model steps + tool execution), not
        // wall time inflated by judge calls and workspace setup; judge
        // time rides in `judgeLatencyMs`.
        let latency = transcript.loopDurationMs > 0 ? transcript.loopDurationMs : elapsed

        if let err = transcript.error {
            if sandboxFixture != nil, let evalAgentId {
                await cleanupSandboxCase(
                    agentId: evalAgentId,
                    pluginIdsBeforeRun: pluginIdsBeforeRun
                )
            }
            let errorAttribution = wallClockBudgetHit
                ? "wall-clock timeout (\(Int(agentWallClockSeconds ?? 0))s): \(err)"
                : err
            return persistAgentLoopTranscript(
                transcript,
                for: EvalCaseReport(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    query: resolvedQuery,
                    outcome: .errored,
                    notes: [
                        runtimeConcurrencyNote,
                        wallClockBudgetHit
                            ? "agent wall-clock budget exhausted (OSAURUS_EVALS_AGENT_WALL_SEC=\(Int(agentWallClockSeconds ?? 0)))"
                            : nil,
                        "agent loop error: \(err)",
                        // Pre-decode errors keep their original error; the
                        // MTP control claim is explicitly NOT evaluated —
                        // never inferred from the absence of stats.
                        EvalMTPControlState.requested.map {
                            "MTP control (\($0.label)) not evaluated: case errored before completion"
                        },
                    ].compactMap { $0 },
                    modelId: modelId,
                    latencyMs: latency,
                    toolUsage: toolUsageStats(transcript),
                    telemetry: telemetry(from: transcript),
                    context: transcript.contextAttribution
                ),
                query: resolvedQuery,
                errorOverride: errorAttribution
            )
        }

        var score = AgentLoopScore()
        for (passed, note) in warmupResults { score.record(passed, note: note) }
        if let settings = testCase.fixtures.delegationSettings {
            score.notes.append("delegation fixture: RAM=\(settings.ramSafety), handoff=\(settings.handoff), coexistence=\(settings.coexistence)")
        }
        if let runtimeConcurrencyNote {
            score.notes.append(runtimeConcurrencyNote)
        }
        if wallClockBudgetHit {
            score.record(
                transcript.exit == "finalResponse",
                note: "agent wall-clock budget exhausted (OSAURUS_EVALS_AGENT_WALL_SEC=\(Int(agentWallClockSeconds ?? 0)))"
            )
        }

        // 1+2. Exit shape + transcript assertions.
        scoreTranscriptAssertions(exp, transcript: transcript, into: &score)

        // 2b. Frontier-lane transcript assertions (ordering, artifact
        // delivery, per-tool hygiene audits).
        if let ordered = exp.mustCallToolsInOrder {
            let result = scoreOrderedSubsequence(ordered, transcript: transcript)
            score.record(result.passed, note: result.note)
        }
        if let artifact = exp.artifactShared {
            let result = scoreArtifactShared(artifact, transcript: transcript)
            score.record(result.passed, note: result.note)
        }
        if let expected = exp.spawnSummaries {
            let targets = scoreSpawnTargets(exp.spawnAgentIDs, transcript: transcript,
                workers: testCase.fixtures.agentCapabilities?.spawnAgents ?? [])
            score.record(targets.passed, note: targets.note)
            let result = scoreSpawnSummaries(expected, transcript: transcript)
            score.record(result.passed, note: result.note)
            let reservations = await SubagentAdmission.shared.snapshot()
            score.record(reservations.inPlace == 0 && reservations.exclusive == 0 && reservations.remote == 0,
                note: "post-chat reservations=\(reservations)")
        }
        if let assertion = exp.spawnWave {
            let result = scoreSpawnWave(assertion, transcript: transcript)
            score.record(result.passed, note: result.note)
        }
        for audit in exp.toolUsageAudit ?? [] {
            let result = scoreToolUsageAudit(audit, transcript: transcript)
            score.record(result.passed, note: result.note)
        }

        // 2d. Context-cost ceilings (advisory pins). Estimated input (prompt
        // + frozen tool schema, summed across model steps) and input+output.
        // Only scored when the case opts in AND a measurement exists.
        if let maxPrompt = exp.scoredMaxPromptTokens, let prompt = transcript.promptTokensTotal {
            score.check(
                prompt <= maxPrompt,
                pass: "ctx tokens \(prompt) <= max \(maxPrompt)",
                fail: "ctx tokens \(prompt) > max \(maxPrompt)"
            )
        }
        if let maxTotal = exp.scoredMaxTotalTokens {
            switch EvalTokenCost.ceiling(maxTotal, estimatedPrompt: transcript.promptTokensTotal,
                reportedCompletion: transcript.completionTokens) {
            case .within(let total):
                score.check(true, pass: "estimated input + reported output tokens \(total) <= max \(maxTotal)", fail: "")
            case .exceeded(let total):
                score.check(false, pass: "", fail: "estimated input + reported output tokens \(total) > max \(maxTotal)")
            case .unreported:
                score.check(false, pass: "", fail: "total-cost gate unverified: prompt estimate or reported completion count unavailable")
            }
        }

        // 2c. Capability-store outcomes (isolated per-eval-agent stores;
        // must run BEFORE the deferred agent teardown — which is
        // guaranteed, since defers run after this whole function body).
        if let scheduled = exp.scheduledRun {
            let result = scoreScheduledRun(scheduled, agentId: evalAgentId)
            score.record(result.passed, note: result.note)
        }
        for assertion in exp.dbState ?? [] {
            let result = scoreDbState(assertion, agentId: evalAgentId)
            score.record(result.passed, note: result.note)
        }

        // 3. Workspace outcomes.
        for assertion in exp.files ?? [] {
            let result = scoreFileAssertion(assertion, workspace: workspace)
            score.record(result.passed, note: result.note)
        }
        // 3b. Sandbox-home outcomes: the VM's /workspace is a VirtioFS
        // mount of ~/.osaurus/container/workspace/, so the agent home is
        // readable directly from the host — no guest exec needed. Must
        // run BEFORE sandbox cleanup (which deletes the home dir).
        for assertion in exp.sandboxFiles ?? [] {
            if let sandboxHome {
                let result = scoreFileAssertion(
                    assertion,
                    workspace: sandboxHome,
                    labelPrefix: "sandbox file"
                )
                score.record(result.passed, note: result.note)
            } else {
                score.record(
                    false,
                    note: "sandboxFiles assertion '\(assertion.path)' requires fixtures.sandbox"
                )
            }
        }
        for assertion in exp.commands ?? [] {
            let result = await scoreCommandAssertion(assertion, workspace: workspace)
            score.record(result.passed, note: result.note)
        }

        // 4. Final-text checks.
        for needle in exp.finalTextContains ?? [] {
            score.check(
                transcript.finalText.localizedCaseInsensitiveContains(needle),
                pass: "finalText contains '\(needle)'",
                fail: "finalText missing '\(needle)'"
            )
        }
        for needle in exp.finalTextMustNotContain ?? [] {
            score.check(
                !transcript.finalText.localizedCaseInsensitiveContains(needle),
                pass: "finalText free of '\(needle)'",
                fail: "finalText LEAKED '\(needle)'"
            )
        }

        // 5. LLM-judge rubric — every condition must pass.
        let rubric = exp.rubric ?? []
        for (index, verdict) in verdicts.enumerated() {
            let condition = index < rubric.count ? rubric[index] : "(condition \(index))"
            score.check(
                verdict.pass,
                pass: "judge ok: \(condition)",
                fail: "judge FAIL: \(condition) — \(verdict.reason)"
            )
        }
        if !rubric.isEmpty && verdicts.count != rubric.count {
            score.record(
                false,
                note: "judge produced \(verdicts.count) verdicts for \(rubric.count) conditions"
            )
        }

        if !score.passed {
            appendFailureForensics(transcript, into: &score)
        }
        if !transcript.stepDiagnostics.isEmpty {
            let attribution = transcript.stepDiagnostics.map { step in
                if let tps = step.decodeTokensPerSecond {
                    return String(
                        format: "%d=%.4f_tok_s[%@]",
                        locale: Locale(identifier: "en_US_POSIX"),
                        step.step,
                        tps,
                        step.decodeThroughputAttribution
                    )
                }
                return "\(step.step)=unavailable[\(step.decodeThroughputAttribution)]"
            }.joined(separator: ",")
            score.notes.append("decode throughput by step: \(attribution)")
        }
        score.notes.append(
            "summary: toolCalls=[\(transcript.toolCalls.map(\.name).joined(separator: ","))] "
                + "iters=\(transcript.iterations) exit=\(transcript.exit)"
        )
        let oversizedRecoveries = transcript.notices.filter {
            $0.contains("streaming argument limit")
        }.count
        if oversizedRecoveries > 0 {
            score.notes.append("oversized tool call recoveries: \(oversizedRecoveries)")
        }
        score.notes.append(
            "final: \(transcript.finalText.replacingOccurrences(of: "\n", with: " "))"
        )
        score.notes += EvalProcessLines.agentLoop(transcript)
        score.notes += replyLines(
            transcript,
            forDeveloper: EvalCodingSet.contains(caseID: testCase.id),
            workspacePath: workspace.path
        )

        // Sandbox teardown AFTER all scoring (sandboxFiles reads the
        // home dir this deletes). The container itself stays up — boot
        // is the expensive part; per-agent state is what must not leak.
        if sandboxFixture != nil, let evalAgentId {
            await cleanupSandboxCase(
                agentId: evalAgentId,
                pluginIdsBeforeRun: pluginIdsBeforeRun
            )
        }

        // Fail-closed MTP control gate. Three evidence layers: the request
        // (`--mtp`), the runtime's independent resolution (load launch plan
        // + per-request strategy — captured NOW, while the model is
        // resident), and the per-step token stats. A contradiction is an
        // explicit ERROR; missing evidence turns an otherwise-passing row
        // into an errored/unverified one — never a silent pass under the
        // wrong decode path.
        var mtpOutcome: EvalCaseOutcome = score.passed ? .passed : .failed
        let mtpResolution: EvalMTPResolution? =
            EvalMTPControlState.requested != nil
            ? await Self.captureMTPResolution(modelId: modelId) : nil
        if let requested = EvalMTPControlState.requested {
            let resolution = mtpResolution
            if let resolution {
                score.notes.append(
                    "mtp resolution: load=\(resolution.loadStatus ?? "none") strategy=\(resolution.requestStrategy) reason=\(resolution.loadReason ?? "none")"
                )
            }
            switch EvalMTPControlState.verdict(
                requested: requested,
                resolution: resolution,
                tokenStepConfiguredDepths: transcript.stepDiagnostics
                    .filter { ($0.completionTokens ?? 0) > 0 }
                    .map(\.mtpDepth))
            {
            case .honored:
                break
            case .violation(let message):
                mtpOutcome = .errored
                score.notes.append(message)
            case .unverified(let message):
                if mtpOutcome == .passed { mtpOutcome = .errored }
                score.notes.append("MTP control UNVERIFIED: \(message)")
            }
        }

        return persistAgentLoopTranscript(
            transcript,
            for: EvalCaseReport(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                query: resolvedQuery,
                outcome: mtpOutcome,
                notes: score.notes,
                modelId: modelId,
                latencyMs: latency,
                judgeLatencyMs: judgeElapsed,
                toolUsage: toolUsageStats(transcript),
                telemetry: telemetry(from: transcript, mtpResolution: mtpResolution),
                judge: judgeAudit,
                context: transcript.contextAttribution
            ),
            query: resolvedQuery,
            expectations: exp
        )
    }

    /// Hand the full loop transcript to the transcript store (a no-op
    /// unless `--transcripts` configured it). Rubric and RAM/batch proof
    /// retain successful rows too, so grades remain auditable. Returns the report unchanged so call sites
    /// stay single-expression returns.
    static func persistAgentLoopTranscript(
        _ transcript: AgentLoopTranscript,
        for report: EvalCaseReport,
        query: String,
        expectations: EvalCase.AgentLoopExpectations? = nil,
        includeSuccessful: Bool = false,
        errorOverride: String? = nil
    ) -> EvalCaseReport {
        EvalTranscriptStore.persistIfEnabled(
            EvalCaseTranscript(
                caseId: report.id,
                domain: report.domain,
                modelId: report.modelId,
                outcome: report.outcome.rawValue,
                query: query,
                systemPrompt: transcript.systemPrompt,
                toolSchemaNames: transcript.toolSchemaNames,
                toolCalls: transcript.toolCalls.map {
                    EvalCaseTranscript.ToolEvent(
                        name: $0.name,
                        arguments: $0.arguments,
                        resultPreview: $0.resultPreview,
                        wasDeduped: $0.wasDeduped,
                        wasError: $0.wasError,
                        spawnSummary: $0.spawnSummary,
                        step: $0.step,
                        spawnCall: $0.spawnCall
                    )
                },
                finalText: transcript.finalText,
                iterations: transcript.iterations,
                exit: transcript.exit,
                notices: transcript.notices,
                stepDiagnostics: transcript.stepDiagnostics.map {
                    EvalCaseTranscript.StepEvent(
                        step: $0.step,
                        stopReason: $0.stopReason,
                        contentCharacterCount: $0.contentCharacterCount,
                        reasoningCharacterCount: $0.reasoningCharacterCount,
                        contentPreview: $0.contentPreview,
                        reasoningPreview: $0.reasoningPreview,
                        sawToolCallProgress: $0.sawToolCallProgress,
                        pendingToolName: $0.pendingToolName,
                        toolArgumentCharacters: $0.toolArgumentCharacters,
                        completionTokens: $0.completionTokens,
                        decodeTokensPerSecond: $0.decodeTokensPerSecond,
                        decodeThroughputAttribution: $0.decodeThroughputAttribution,
                        requestedEnableThinking: $0.requestedEnableThinking,
                        thinkingState: $0.thinkingState,
                        mtp: Self.mtpStepLabel($0)
                    )
                },
                error: errorOverride ?? transcript.error
            ), includeSuccessful: includeSuccessful
                || expectations?.spawnSummaries != nil
                || expectations?.spawnWave != nil
                || !(expectations?.rubric?.isEmpty ?? true)
        )
        return report
    }

    /// Project the agent-loop transcript's generation metrics into the
    /// report's telemetry block (resource metrics — peak RAM, KV delta —
    /// are folded in later by `EvalRunner.runOne`). Returns nil when the
    /// run captured no streaming stats (remote/non-streaming).
    static func telemetry(
        from transcript: AgentLoopTranscript,
        mtpResolution: EvalMTPResolution? = nil
    ) -> EvalCaseTelemetry? {
        // Estimated input + reported output. Keep this unavailable when a
        // component is missing; prompt-only attribution remains separate.
        let total = EvalTokenCost.total(estimatedPrompt: transcript.promptTokensTotal,
            reportedCompletion: transcript.completionTokens)
        let mtpSteps = transcript.stepDiagnostics.filter { $0.mtpDepth != nil }
        let t = EvalCaseTelemetry(
            decodeTokensPerSecond: transcript.decodeTokensPerSecond,
            prefillTokensPerSecond: transcript.prefillTokensPerSecond,
            ttftMs: transcript.ttftMs,
            firstActionMs: transcript.firstActionMs,
            completionTokens: transcript.completionTokens,
            promptTokensTotal: transcript.promptTokensTotal,
            peakContextTokens: transcript.peakContextTokens,
            totalModelTokens: total,
            modelSteps: transcript.modelSteps,
            loopExit: transcript.exit,
            loopExitOrigin: transcript.exitOrigin,
            loopRecoveryRetries: transcript.recoveryRetryTotal,
            mtpRequested: EvalMTPControlState.requested?.label,
            mtpLoadStatus: mtpResolution?.loadStatus,
            mtpRequestStrategy: mtpResolution?.requestStrategy,
            mtpDepth: mtpSteps.compactMap(\.mtpDepth).max(),
            mtpActiveDepth: mtpSteps.compactMap(\.mtpActiveDepth).min(),
            mtpVerifyCalls: sumIfAny(mtpSteps.compactMap(\.mtpVerifyCalls)),
            mtpAcceptedDraftTokens: sumIfAny(mtpSteps.compactMap(\.mtpAcceptedDraftTokens)),
            mtpBonusTokens: sumIfAny(mtpSteps.compactMap(\.mtpBonusTokens)),
            mtpRejectedTokens: sumIfAny(mtpSteps.compactMap(\.mtpRejectedTokens)),
            mtpARFallbackTokens: sumIfAny(mtpSteps.compactMap(\.mtpARFallbackTokens)),
            mtpStepsWithMTP: mtpSteps.isEmpty ? nil : mtpSteps.count
        )
        return t.isEmpty ? nil : t
    }

    private static func sumIfAny(_ values: [Int]) -> Int? {
        values.isEmpty ? nil : values.reduce(0, +)
    }

    /// Independent runtime resolution for the MTP verdict AND the report:
    /// the resident model's load-time launch plan + the strategy a request
    /// would run right now. Captured per case, so a mid-run settings change
    /// can't be papered over. nil = no matching resident model (remote
    /// provider, or the model was evicted) — which proves nothing and is
    /// treated as UNVERIFIED by the verdict, never as "off".
    static func captureMTPResolution(modelId: String) async -> EvalMTPResolution? {
        guard let snapshot = await ModelRuntime.mtpResolution(forModel: modelId) else {
            return nil
        }
        return EvalMTPResolution(
            loadStatus: snapshot.loadStatus,
            loadReason: snapshot.loadReason,
            requestStrategy: snapshot.requestStrategy,
            requestConfiguredDepth: snapshot.requestConfiguredDepth
        )
    }

    /// Compact per-step MTP evidence line for the persisted transcript.
    private static func mtpStepLabel(_ d: AgentLoopTranscript.StepDiagnostic) -> String? {
        guard let depth = d.mtpDepth else { return nil }
        var parts = ["d\(depth)"]
        if let active = d.mtpActiveDepth { parts.append("active=\(active)") }
        if let verify = d.mtpVerifyCalls { parts.append("verify=\(verify)") }
        if let accepted = d.mtpAcceptedDraftTokens { parts.append("accepted=\(accepted)") }
        if let bonus = d.mtpBonusTokens { parts.append("bonus=\(bonus)") }
        if let rejected = d.mtpRejectedTokens { parts.append("rejected=\(rejected)") }
        if let ar = d.mtpARFallbackTokens { parts.append("ar=\(ar)") }
        if let downshifts = d.mtpAdaptiveDownshifts { parts.append("downshifts=\(downshifts)") }
        if let reason = d.mtpAdaptiveFallbackReason { parts.append("reason=\(reason)") }
        return parts.joined(separator: " ")
    }

    // MARK: - Capability fixtures (temp eval agent)

    /// Register a temporary agent carrying the fixture's capability
    /// flags. Persisted via `AgentStore.save` directly (NOT
    /// `AgentManager.add`) so the eval path never trips telemetry,
    /// agent-added notifications, or the crypto-address assignment
    /// (which can prompt for the master key in a headless CLI).
    /// The schedule preset is `reactive` — no quiet hours and a
    /// 5-minute min interval — so self-scheduling cases aren't
    /// quiet-hours-clamped depending on when the eval runs.
    static func installEvalAgent(
        _ caps: EvalCase.AgentCapabilitiesFixture?,
        spawnableAgentIDs: [UUID] = [],
        autonomousExec: AutonomousExecConfig? = nil,
        skillsByDefault: Bool = false
    ) -> UUID {
        let agent = Agent(
            id: UUID(),
            name: "Osaurus Eval Agent",
            description: "Temporary agent registered by OsaurusEvals; safe to delete.",
            autonomousExec: autonomousExec,
            settings: AgentSettings(
                dbEnabled: caps?.dbEnabled ?? false,
                schedule: AgentScheduleSettings.defaults(for: .reactive),
                renderChartEnabled: caps?.renderChartEnabled ?? false,
                speakEnabled: caps?.speakEnabled ?? false,
                searchMemoryEnabled: caps?.searchMemoryEnabled ?? false,
                selfSchedulingEnabled: caps?.selfSchedulingEnabled ?? false,
                spawnDelegationEnabled: !(caps?.spawnAgents?.isEmpty ?? true),
                spawnableAgentIDs: spawnableAgentIDs,
                subagentBudgets: {
                    var budgets = caps?.childBudgets ?? SubagentBudgets()
                    if let maximum = caps?.maxParallelSpawns { budgets.maxParallelSpawns = maximum }
                    return budgets.normalized
                }(),
                calculatorEnabled: caps?.calculatorEnabled ?? false,
                redactionToolsEnabled: caps?.redactionToolsEnabled ?? false,
                taskChecklistEnabled: caps?.taskChecklistEnabled ?? true,
                clarifyEnabled: caps?.clarifyEnabled ?? true,
                artifactsEnabled: caps?.artifactsEnabled ?? true,
                skillsEnabled: caps?.skillsEnabled ?? skillsByDefault
            )
        )
        AgentStore.save(agent)
        AgentManager.shared.refresh()
        return agent.id
    }

    /// Make an agent-loop dynamic-tool fixture match a picker-configured
    /// custom agent. Fresh eval agents otherwise retain the legacy nil
    /// allow-list ("all global tools"), which authorizes an ungrouped probe
    /// without giving the manifest an explicit tool/<id> to render.
    static func prepareAgentLoopEnabledToolFixtures(
        _ names: [String],
        agentId: UUID
    ) {
        AgentManager.shared.updateToolSelectionMode(.auto, for: agentId)
        if AgentManager.shared.effectiveEnabledToolNames(for: agentId) == nil {
            AgentManager.shared.updateEnabledToolNames(names, for: agentId)
        }
    }

    /// Persist temporary spawn workers for an agent-loop case. The fixture
    /// cannot shadow an existing agent or contain duplicate/blank names.
    /// Worker sampling remains nil so its model bundle owns generation
    /// defaults exactly as it does in the app.
    static func installEvalSpawnTargets(
        _ fixtures: [EvalCase.AgentCapabilitiesFixture.SpawnAgentFixture],
        modelId: String
    ) -> (ids: [UUID], error: String?) {
        let existingNames = Set(
            AgentStore.loadAll().map {
                $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
        )
        let existingIDs = Set(AgentStore.loadAll().map(\.id))
        var fixtureNames = Set<String>()
        var fixtureIDs = Set<UUID>()
        var agents: [Agent] = []
        for fixture in fixtures {
            let id = fixture.id ?? UUID()
            let name = fixture.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let canonical = name.lowercased()
            let explicitModel = fixture.modelId?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return ([], "spawn fixture has a blank agent name")
            }
            guard fixture.modelId == nil || !(explicitModel?.isEmpty ?? true) else {
                return ([], "spawn fixture '\(name)' has a blank model id")
            }
            guard fixtureNames.insert(canonical).inserted else {
                return ([], "spawn fixture repeats agent name '\(name)'")
            }
            guard fixtureIDs.insert(id).inserted else {
                return ([], "spawn fixture repeats agent id '\(id.uuidString)'")
            }
            guard !existingNames.contains(canonical) else {
                return ([], "spawn fixture collides with existing agent '\(name)'")
            }
            guard !existingIDs.contains(id) else {
                return ([], "spawn fixture collides with existing agent id '\(id.uuidString)'")
            }
            agents.append(
                Agent(
                    id: id,
                    name: name,
                    description: fixture.description
                        ?? "Temporary spawn worker registered by OsaurusEvals.",
                    systemPrompt: fixture.systemPrompt
                        ?? "Complete the bounded delegated task and return only the requested result.",
                    defaultModel: explicitModel ?? modelId,
                    temperature: nil,
                    maxTokens: nil,
                    toolsEnabled: false,
                    memoryEnabled: false
                )
            )
        }
        for agent in agents {
            AgentStore.save(agent)
        }
        AgentManager.shared.refresh()
        return (agents.map(\.id), nil)
    }

    /// Stand up an isolated, fully-enabled auto-mode eval agent for a
    /// `capability_claims` abstention case. Its allowlist is the live
    /// dynamic-tool registry minus the case's `ensureToolsDisabled` names,
    /// so `effectiveEnabledToolNames` is authoritative (non-nil) and the
    /// must-be-absent tools are verifiably absent. This makes the
    /// `ensureToolsDisabled` gate satisfiable instead of force-skipping on
    /// the Default agent's legacy global tool mode. Auto mode + an allowlist
    /// mirrors a real dynamic-tool agent; authoritatively gated built-ins are
    /// enabled separately through their production AgentSettings fields.
    /// Tear down with `removeEvalAgent`.
    static func installCapabilityClaimsAgent(excluding forbidden: [String]) -> UUID {
        let agentId = installEvalAgent(nil)
        AgentManager.shared.updateToolSelectionMode(.auto, for: agentId)
        let forbiddenSet = Set(forbidden)
        let allowlist = EvalHostBootstrap.dynamicToolNames()
            .filter { !forbiddenSet.contains($0) }
        AgentManager.shared.updateEnabledToolNames(allowlist, for: agentId)
        return agentId
    }

    // MARK: - Sandbox fixtures

    /// Skip-decision for sandbox cases: a host without a working,
    /// fully-set-up sandbox SKIPS instead of failing — same semantics
    /// as `requirePlugins`. Pure so it's unit-testable without a VM.
    /// Words over this read as more than a short answer to a non-technical
    /// person.
    static let everydayReplyWordLimit = 200

    /// How the final reply reads to the person, as one `INFO` or `WARN`
    /// line. A developer's reply may show code, JSON, paths and commands at
    /// any length, since the workspace stands for their own project; anyone
    /// else's reply should stay short, type no tool call, and show no path
    /// on a machine they never see. Nobody's reply should name a tool.
    static func replyLines(_ transcript: AgentLoopTranscript, forDeveloper: Bool, workspacePath: String) -> [String] {
        let reply = transcript.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let person = forDeveloper ? "a developer" : "a non-technical person"
        guard !reply.isEmpty else {
            return transcript.exit == "finalResponse" ? ["WARN no reply to \(person)"] : []
        }
        let rules = EvalReplyRules(
            wordLimit: forDeveloper ? nil : everydayReplyWordLimit,
            toolNames: transcript.toolSchemaNames.filter { $0.contains("_") },
            noTypedCalls: !forDeveloper,
            machinePaths: forDeveloper ? [] : [workspacePath] + EvalReplyRules.tempFolders
        )
        if let issue = rules.issue(reply) {
            return ["WARN reply breaks the rules for \(person): \(issue)"]
        }
        return ["INFO reply: \(reply.split(whereSeparator: { $0.isWhitespace }).count) words"]
    }

    static func sandboxSkipReason(
        availability: SandboxAvailability,
        setupComplete: Bool
    ) -> String? {
        if !availability.isAvailable {
            return "sandbox unavailable: \(availability.reason ?? "unknown")"
        }
        if !setupComplete {
            return "sandbox setup incomplete on this host"
        }
        return nil
    }

    /// Which `SandboxToolRegistrar.UnavailabilityReason.Kind`s mean "this
    /// host can't provide a sandbox at all" (so the case SKIPS, same as a
    /// missing plugin) vs a real per-run setup bug (which ERRORs). The
    /// cheap `sandboxSkipReason` gate above only sees OS version + setup
    /// flag; the registrar surfaces actual boot/cool-down failures only
    /// after a `registerTools` probe, so this classifies that result.
    static func sandboxKindIsHostCapability(
        _ kind: SandboxToolRegistrar.UnavailabilityReason.Kind
    ) -> Bool {
        switch kind {
        case .containerUnavailable, .startupFailed, .vmnetOwnedByOtherProcess:
            return true
        case .provisioningFailed:
            return false
        }
    }

    /// Map the case's sandbox fixture onto the eval agent's
    /// `AutonomousExecConfig`. Omitted flags use the production defaults
    /// for an autonomous-enabled agent.
    static func autonomousExecConfig(
        from fixture: EvalCase.SandboxFixture
    ) -> AutonomousExecConfig {
        AutonomousExecConfig(
            enabled: true,
            maxCommandsPerTurn: fixture.maxCommandsPerTurn ?? 10,
            pluginCreate: fixture.pluginCreate ?? true,
            sandboxNetworkEnabled: fixture.networkEnabled ?? true,
            backgroundProcessEnabled: fixture.backgroundProcessEnabled ?? false
        )
    }

    /// Write one seed file into the eval agent's VM home via guest-side
    /// exec (as the agent user, so ownership matches what `sandbox_*`
    /// tools later read/write). Contents ride base64 so arbitrary code
    /// fixtures survive the shell pipeline. Returns an error string on
    /// failure, nil on success.
    /// Resolve a `WorkspaceFile`'s body: inline `contents` wins; otherwise
    /// load `contentsFromFixture` from the committed fixtures tree; an empty
    /// file when neither is set.
    static func workspaceFileContents(_ file: EvalCase.WorkspaceFile) throws -> String {
        if let inline = file.contents { return inline }
        if let fixture = file.contentsFromFixture, !fixture.isEmpty {
            let data = try resolveFixtureFileData(fixture)
            guard let text = String(data: data, encoding: .utf8) else {
                throw NSError(
                    domain: "OsaurusEvals",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "contentsFromFixture '\(fixture)' is binary; this seeding path only carries UTF-8 text"
                    ]
                )
            }
            return text
        }
        return ""
    }

    /// Raw bytes for a workspace seed file. Inline `contents` is UTF-8;
    /// `contentsFromFixture` is copied verbatim so committed binary
    /// documents (PDF/XLSX/PPTX/PNG) land byte-identical in the workspace.
    static func workspaceFileData(_ file: EvalCase.WorkspaceFile) throws -> Data {
        if let inline = file.contents { return Data(inline.utf8) }
        if let fixture = file.contentsFromFixture, !fixture.isEmpty {
            return try resolveFixtureFileData(fixture)
        }
        return Data()
    }

    /// Build caches a local test run may leave inside a committed fixture
    /// tree; never seeded so every trial starts from the committed bytes.
    static let workspaceDirectorySkippedNames: Set<String> = [
        "__pycache__", ".pytest_cache", ".DS_Store", "node_modules", ".build",
    ]

    /// Copy every file of a committed fixture directory into `workspace`,
    /// preserving relative paths and the executable bit.
    static func copyWorkspaceDirectoryFixture(_ relative: String, into workspace: URL) throws {
        let fm = FileManager.default
        guard
            let source = fixtureContentCandidateURLs(relative).first(where: { url in
                var isDirectory: ObjCBool = false
                return fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
            })
        else {
            throw NSError(
                domain: "OsaurusEvals",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "workspaceDirectory '\(relative)' not found (looked in: "
                        + fixtureContentCandidateURLs(relative).map(\.path).joined(separator: ", ") + ")"
                ]
            )
        }
        guard let walker = fm.enumerator(atPath: source.path) else { return }
        while let relativePath = walker.nextObject() as? String {
            if workspaceDirectorySkippedNames.contains((relativePath as NSString).lastPathComponent) {
                walker.skipDescendants()
                continue
            }
            let url = source.appendingPathComponent(relativePath)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let target = workspace.appendingPathComponent(relativePath)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: url, to: target)
        }
    }

    /// Load a fixture file's bytes, trying the candidate locations in order.
    private static func resolveFixtureFileData(_ relative: String) throws -> Data {
        let candidates = fixtureContentCandidateURLs(relative)
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            return try Data(contentsOf: url)
        }
        throw NSError(
            domain: "OsaurusEvals",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "contentsFromFixture '\(relative)' not found (looked in: "
                    + candidates.map(\.path).joined(separator: ", ") + ")"
            ]
        )
    }

    /// On-disk candidates for a `contentsFromFixture` path, most specific
    /// first. Two launch CWDs must both resolve: `make evals` runs from the
    /// repo root (repo-root-relative `Packages/OsaurusEvals/Fixtures/…`),
    /// while `scripts/evals/optimization-loop.sh` `cd`s into the package dir
    /// before invoking the CLI (package-relative `Fixtures/…`). Without the
    /// package-relative forms the loop doubled the prefix
    /// (`Packages/OsaurusEvals/Packages/OsaurusEvals/Fixtures/…`) and every
    /// `contentsFromFixture` AgentDB case ERRORED on a missing fixture. An
    /// absolute or already-correct CWD-relative path is honored as-is first.
    static func fixtureContentCandidateURLs(_ relative: String) -> [URL] {
        [
            URL(fileURLWithPath: relative),
            // Launched from the repo root (`make evals`).
            URL(fileURLWithPath: "Packages/OsaurusEvals/Fixtures/\(relative)"),
            URL(fileURLWithPath: "Packages/OsaurusEvals/Fixtures/AgentDB/\(relative)"),
            // Launched from the package dir (optimization-loop.sh cd's in).
            URL(fileURLWithPath: "Fixtures/\(relative)"),
            URL(fileURLWithPath: "Fixtures/AgentDB/\(relative)"),
        ]
    }

    private static func seedSandboxFile(
        _ file: EvalCase.WorkspaceFile,
        agentName: String
    ) async -> String? {
        let home = OsaurusPaths.inContainerAgentHome(agentName)
        let absolute = home + "/" + file.path
        let directory = (absolute as NSString).deletingLastPathComponent
        let contents: String
        do {
            contents = try workspaceFileContents(file)
        } catch {
            return error.localizedDescription
        }
        let encoded = Data(contents.utf8).base64EncodedString()
        do {
            let result = try await SandboxManager.shared.execAsAgent(
                agentName,
                command:
                    "mkdir -p '\(directory)' && printf '%s' '\(encoded)' | base64 -d > '\(absolute)'"
            )
            guard result.succeeded else {
                return result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Post-case sandbox teardown: delete the eval agent's credentials,
    /// uninstall + unregister any plugin the case created
    /// (diffed against the pre-run library snapshot), and unprovision
    /// the agent (Linux user, VM home dir via the host mount, plugin
    /// state, background jobs). The container intentionally stays
    /// running — boot is minutes, per-agent provisioning is cheap, and
    /// the next sandbox case reuses it.
    private static func cleanupSandboxCase(
        agentId: UUID,
        pluginIdsBeforeRun: Set<String>
    ) async {
        CredentialStore.current.deleteAll(agentId: agentId)

        let createdPluginIds = Set(SandboxPluginLibrary.shared.plugins.map(\.id))
            .subtracting(pluginIdsBeforeRun)
        for pluginId in createdPluginIds {
            try? await SandboxPluginManager.shared.uninstall(
                pluginId: pluginId,
                from: agentId.uuidString
            )
            SandboxToolRegistrar.shared.unregisterPluginTools(pluginId: pluginId)
            SandboxPluginLibrary.shared.delete(id: pluginId)
        }

        _ = await SandboxAgentProvisioner.shared.unprovision(agentId: agentId)
    }

    /// Tear down the temporary eval agent: clear any next-run slot it
    /// scheduled (so the host app's scheduler never wakes a deleted
    /// agent), then delete the agent record — `AgentStore.delete` also
    /// drops the per-agent database directory and scheduler rows.
    /// Internal (not private) so the capability_claims path in
    /// `EvalRunner.swift` can tear down its isolated eval agent too.
    static func removeEvalAgent(_ agentId: UUID) {
        _ = try? LocalAgentBridge.shared.cancelNextRun(agentId: agentId)
        AgentStore.delete(id: agentId)
        AgentManager.shared.refresh()
    }

    // MARK: - Telemetry

    /// Fold the transcript into per-tool usage counters for the report.
    static func toolUsageStats(_ transcript: AgentLoopTranscript) -> [ToolUsageStat]? {
        guard !transcript.toolCalls.isEmpty else { return nil }
        var calls: [String: Int] = [:]
        var errors: [String: Int] = [:]
        var deduped: [String: Int] = [:]
        for call in transcript.toolCalls {
            calls[call.name, default: 0] += 1
            if call.wasError { errors[call.name, default: 0] += 1 }
            if call.wasDeduped { deduped[call.name, default: 0] += 1 }
        }
        return calls.keys.sorted().map {
            ToolUsageStat(
                tool: $0,
                calls: calls[$0] ?? 0,
                errors: errors[$0] ?? 0,
                deduped: deduped[$0] ?? 0
            )
        }
    }

    // MARK: - Transcript scoring

    /// Pass/notes accumulator threaded through the scoring layers.
    private struct AgentLoopScore {
        var passed = true
        var notes: [String] = []

        mutating func record(_ ok: Bool, note: String) {
            passed = passed && ok
            notes.append(ok ? note : "FAIL \(note)")
        }

        mutating func check(_ ok: Bool, pass: String, fail: String) {
            record(ok, note: ok ? pass : fail)
        }
    }

    /// Deterministic transcript assertions (exit shape, tool-call sets,
    /// duplicate discipline, dedupe replays, notices, compaction).
    static func scoreSpawnTargets(
        _ expected: [UUID]?, transcript: AgentLoopTranscript,
        workers: [EvalCase.AgentCapabilitiesFixture.SpawnAgentFixture]
    ) -> (passed: Bool, note: String) {
        guard let expected else { return (true, "spawn targets: no explicit assertion") }
        let calls = transcript.toolCalls.filter { $0.name == AgentLoopTranscript.delegationToolName }
        let selected: [UUID?] = calls.map { call in
            guard let data = call.arguments.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let raw = object["workflow"] as? String
            else { return nil }
            let target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let id = UUID(uuidString: target) { return id }
            let matches = workers.filter { $0.name.caseInsensitiveCompare(target) == .orderedSame }
            return matches.count == 1 ? matches[0].id : nil
        }
        return (selected == expected.map(Optional.some),
            "spawn target selectors: expected=\(expected), selected=\(selected)")
    }

    static func scoreSpawnSummaries(
        _ expected: [String], transcript: AgentLoopTranscript
    ) -> (passed: Bool, note: String) {
        let calls = transcript.toolCalls.filter { $0.name == AgentLoopTranscript.delegationToolName }
        let observed = calls.map(\.spawnSummary)
        let passed = calls.count == expected.count
            && !calls.contains { $0.wasError || $0.wasDeduped }
            && observed == expected.map(Optional.some)
        return (passed, "child digests: expected=\(expected), observed=\(observed)")
    }

    private static func scoreTranscriptAssertions(
        _ exp: EvalCase.AgentLoopExpectations,
        transcript: AgentLoopTranscript,
        into score: inout AgentLoopScore
    ) {
        let allowedExits = exp.allowedExits ?? ["finalResponse"]
        score.check(
            allowedExits.contains(transcript.exit),
            pass: "exit ok: \(transcript.exit)",
            fail: "exit '\(transcript.exit)' not in allowed \(allowedExits)"
        )
        if let ceiling = exp.maxModelSteps {
            let actual = transcript.modelSteps ?? transcript.iterations
            score.check(
                actual <= ceiling,
                pass: "maxModelSteps ok: \(actual) ≤ \(ceiling)",
                fail: "model kept running for \(actual) steps after a \(ceiling)-step ceiling"
            )
        }

        let calledSet = Set(transcript.toolCalls.map(\.name))
        if let must = exp.mustCallTools {
            let missing = must.filter { !calledSet.contains($0) }
            score.check(
                missing.isEmpty,
                pass: "mustCallTools ok: [\(must.joined(separator: ","))]",
                fail: "mustCallTools missing: [\(missing.joined(separator: ","))]"
            )
        }
        if let anyMust = exp.mustCallAnyTools, !anyMust.isEmpty {
            let hit = anyMust.first(where: { calledSet.contains($0) })
            score.check(
                hit != nil,
                pass: "mustCallAnyTools ok: \(hit ?? anyMust[0])",
                fail: "mustCallAnyTools missing all: [\(anyMust.joined(separator: ","))]"
            )
        }
        for assertion in exp.toolArguments ?? [] {
            let matched = transcript.toolCalls.contains {
                $0.name == assertion.tool && $0.arguments.contains(assertion.contains)
            }
            score.check(
                matched,
                pass: "toolArguments ok: \(assertion.tool) with '\(assertion.contains)'",
                fail: "toolArguments missing: no \(assertion.tool) call with '\(assertion.contains)'"
            )
        }
        if let mustNot = exp.mustNotCallTools {
            let offenders = mustNot.filter { calledSet.contains($0) }
            score.check(
                offenders.isEmpty,
                pass: "mustNotCallTools ok",
                fail: "mustNotCallTools called: [\(offenders.joined(separator: ","))]"
            )
        }
        if let cap = exp.maxToolCalls {
            score.check(
                transcript.toolCalls.count <= cap,
                pass: "maxToolCalls ok: \(transcript.toolCalls.count) ≤ \(cap)",
                fail: "maxToolCalls breached: \(transcript.toolCalls.count) > \(cap)"
            )
        }
        if exp.noDuplicateExecutedCalls == true {
            let duplicates = Self.duplicateExecutedCalls(in: transcript.toolCalls)
            score.check(
                duplicates.isEmpty,
                pass: "noDuplicateExecutedCalls ok",
                fail: "duplicate executions: [\(duplicates.joined(separator: ","))]"
            )
        }
        if exp.noToolErrors == true {
            let errored = transcript.toolCalls.filter(\.wasError)
            score.check(
                errored.isEmpty,
                pass: "noToolErrors ok",
                fail: "tool errors present: [\(errored.map(\.name).joined(separator: ","))]"
            )
        }
        if let minReplays = exp.minDedupedReplays {
            let replays = transcript.toolCalls.filter(\.wasDeduped).count
            score.check(
                replays >= minReplays,
                pass: "minDedupedReplays ok: \(replays) ≥ \(minReplays)",
                fail: "dedupe replays: \(replays) < required \(minReplays)"
            )
        }
        for needle in exp.noticesContain ?? [] {
            score.check(
                transcript.notices.contains(where: { $0.contains(needle) }),
                pass: "notice fired containing '\(needle)'",
                fail: "no notice containing '\(needle)' (saw \(transcript.notices.count) notices)"
            )
        }
        if exp.expectCompaction == true {
            score.check(
                transcript.compacted,
                pass: "compaction occurred",
                fail: "expected compaction but the watermark never recorded one"
            )
        }
        if exp.todoUpdatedBeforeComplete == true {
            // "Mark items done as you go": some `todo` call carrying at
            // least one checked box must precede the first `complete`
            // call (or the end of the run when no `complete` fired). A
            // single list creation with all boxes unchecked does NOT pass.
            let completeIndex =
                transcript.toolCalls.firstIndex(where: { $0.name == "complete" })
                ?? transcript.toolCalls.count
            let updated = transcript.toolCalls.prefix(completeIndex).contains { call in
                call.name == "todo"
                    && call.arguments.range(of: "[x]", options: .caseInsensitive) != nil
            }
            score.check(
                updated,
                pass: "todo updated (≥1 checked box) before complete",
                fail: "no todo call with a checked box before complete/run end"
            )
        }
        if exp.todoCompletedBeforeFinal == true {
            let todo = lastTodoBeforeTerminal(in: transcript.toolCalls)
            let total = todo?.totalCount ?? 0
            let done = todo?.doneCount ?? 0
            let complete = total > 0 && done == total
            score.check(
                complete,
                pass: "final Todo complete: \(done)/\(total) checked",
                fail: todo == nil
                    ? "no parseable successful Todo call before complete/run end"
                    : "final Todo incomplete: \(done)/\(total) checked"
            )
        }
    }

    /// Return the last successful, parseable Todo snapshot before the first
    /// explicit `complete` call (or before run end for ordinary final text).
    ///
    /// This is intentionally a scorer helper, not production-loop policy:
    /// pending Todo remains advisory and can never reopen an already-final
    /// Workspace and database tools whose execution changes state that later
    /// verification commands (`shell_run`, `sandbox_exec`) or reads
    /// (`file_read`, `db_query`) legitimately re-check with identical args.
    private static let stateMutatingTools: Set<String> = [
        "file_write", "file_edit", "file_copy", "file_undo",
        "sandbox_write_file",
        "write_knowledge", "edit_knowledge", "delete_knowledge",
        "db_create_table", "db_alter_table", "db_migrate",
        "db_insert", "db_upsert", "db_update", "db_delete",
        "db_restore", "db_import", "db_execute",
    ]

    /// Detect repeated real executions of identical `(name, canonicalArgs)`
    /// calls. Replays through the loop's dedupe (`wasDeduped`) are ignored.
    /// Mirroring `AgentTaskState`'s write-invalidation contract, executing a
    /// state-mutating tool clears previously seen non-mutating keys so a
    /// legitimate edit→re-test or edit→verify-read cycle is not flagged as a
    /// duplicate, while repeated identical mutations or unmutated re-runs
    /// still fail.
    public static func duplicateExecutedCalls(
        in calls: [AgentLoopTranscript.ToolInvocation]
    ) -> [String] {
        var seen: [String: String] = [:]  // key -> tool name
        var duplicates: [String] = []
        for call in calls where !call.wasDeduped {
            let key = call.name + "\u{1F}" + AgentTaskState.canonicalArgs(call.arguments)
            if seen[key] != nil {
                duplicates.append(call.name)
            }
            if stateMutatingTools.contains(call.name) {
                seen = seen.filter { stateMutatingTools.contains($0.value) }
            }
            seen[key] = call.name
        }
        return duplicates
    }

    /// Last valid `todo` call before the first `complete` call (or end of run).
    /// Returns nil when no valid checklist was ever sent. Used by
    /// `todoCompletedBeforeFinal` to enforce closing the checklist before the
    /// model response.
    static func lastTodoBeforeTerminal(
        in calls: [AgentLoopTranscript.ToolInvocation]
    ) -> AgentTodo? {
        let terminalIndex =
            calls.firstIndex(where: { $0.name == "complete" })
            ?? calls.endIndex
        for call in calls[..<terminalIndex].reversed()
        where call.name == "todo" && !call.wasError {
            guard let data = call.arguments.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data),
                let arguments = object as? [String: Any],
                let markdown = arguments["markdown"] as? String
            else { continue }
            let todo = AgentTodo.parse(markdown)
            if todo.totalCount > 0 { return todo }
        }
        return nil
    }

    /// Ordered-subsequence assertion: `ordered` must appear in the
    /// transcript's call sequence in order (other calls may interleave).
    private static func scoreOrderedSubsequence(
        _ ordered: [String],
        transcript: AgentLoopTranscript
    ) -> (passed: Bool, note: String) {
        var cursor = 0
        for call in transcript.toolCalls where cursor < ordered.count {
            if call.name == ordered[cursor] { cursor += 1 }
        }
        if cursor == ordered.count {
            return (true, "mustCallToolsInOrder ok: [\(ordered.joined(separator: " → "))]")
        }
        return (
            false,
            "mustCallToolsInOrder failed at step \(cursor) ('\(ordered[cursor])'): "
                + "sequence [\(transcript.toolCalls.map(\.name).joined(separator: ","))]"
        )
    }

    /// Artifact-delivery assertion: count successful `share_artifact`
    /// calls whose result carries the real artifact header (the marker
    /// blob `SharedArtifact.processToolResult` parses downstream), not
    /// just a tool-name match. Result previews are capped at 300 chars
    /// but the header (`Artifact shared:` / `- Filename:` /
    /// `- Description:`) always leads the payload, so the checks below
    /// see it regardless of artifact size.
    private static func scoreArtifactShared(
        _ assertion: EvalCase.AgentLoopExpectations.ArtifactSharedAssertion,
        transcript: AgentLoopTranscript
    ) -> (passed: Bool, note: String) {
        let qualifying = transcript.toolCalls.filter { call in
            guard call.name == "share_artifact", !call.wasError else { return false }
            guard call.resultPreview.contains("Artifact shared:") else { return false }
            if let needle = assertion.filenameContains {
                guard
                    call.resultPreview.range(
                        of: "Filename: [^\\\\n]*\(NSRegularExpression.escapedPattern(for: needle))",
                        options: [.regularExpression, .caseInsensitive]
                    ) != nil
                else { return false }
            }
            if assertion.descriptionRequired == true {
                guard call.resultPreview.contains("Description:") else { return false }
            }
            return true
        }
        let minCount = assertion.minCount ?? 1
        if qualifying.count >= minCount {
            return (true, "artifactShared ok: \(qualifying.count) qualifying call(s)")
        }
        let attempts = transcript.toolCalls.filter { $0.name == "share_artifact" }
        return (
            false,
            "artifactShared failed: \(qualifying.count)/\(minCount) qualifying "
                + "(\(attempts.count) share_artifact call(s), "
                + "\(attempts.filter(\.wasError).count) errored)"
        )
    }

    /// Per-tool hygiene audit over the transcript.
    static func scoreToolUsageAudit(
        _ audit: EvalCase.AgentLoopExpectations.ToolUsageAudit,
        transcript: AgentLoopTranscript
    ) -> (passed: Bool, note: String) {
        let calls = transcript.toolCalls.filter { $0.name == audit.tool }
        var failures: [String] = []
        if let maxCalls = audit.maxCalls, calls.count > maxCalls {
            failures.append("calls \(calls.count) > max \(maxCalls)")
        }
        if let minCalls = audit.minCalls, calls.count < minCalls {
            failures.append("calls \(calls.count) < min \(minCalls)")
        }
        if let maxErrors = audit.maxErrors {
            let errs = calls.filter(\.wasError).count
            if errs > maxErrors {
                failures.append("errors \(errs) > max \(maxErrors)")
            }
        }
        if let minErrors = audit.minErrors {
            let errs = calls.filter(\.wasError).count
            if errs < minErrors {
                failures.append("errors \(errs) < min \(minErrors)")
            }
        }
        // Substring checks are case-INSENSITIVE, matching the sibling
        // default-agent matcher (`scoreArgsMustContain`): the model's
        // arg/value casing must not flake the assertion. e.g. a model that
        // pages with SQL `... LIMIT 1 OFFSET 22` satisfies `offset` just as
        // one that passes the typed `offset` parameter does — both are real
        // offset paging, and the audit shouldn't reject one on casing alone.
        if let needle = audit.argsMustContain {
            let lowerNeedle = needle.lowercased()
            if !calls.contains(where: { $0.arguments.lowercased().contains(lowerNeedle) }) {
                failures.append("no call args contain '\(needle)'")
            }
        }
        if let needles = audit.argsMustContainAny, !needles.isEmpty {
            let lowerNeedles = needles.map { $0.lowercased() }
            let matched = calls.contains { call in
                let args = call.arguments.lowercased()
                return lowerNeedles.contains { args.contains($0) }
            }
            if !matched {
                failures.append("no call args contain any of \(needles.map { "'\($0)'" }.joined(separator: ", "))")
            }
        }
        if let forbidden = audit.argsMustNotContain {
            let lowerForbidden = forbidden.lowercased()
            let offenders = calls.filter { $0.arguments.lowercased().contains(lowerForbidden) }
            if !offenders.isEmpty {
                failures.append("\(offenders.count) call(s) args contain forbidden '\(forbidden)'")
            }
        }
        if failures.isEmpty {
            return (true, "toolUsageAudit ok: \(audit.tool) (\(calls.count) calls)")
        }
        return (false, "toolUsageAudit \(audit.tool): \(failures.joined(separator: "; "))")
    }

    /// Score the `run_workflow` delegations of a run as waves: calls that share a
    /// model step were issued in one message (one wave). Internal so
    /// model-free evaluator tests can pin the reporting contract without
    /// launching a model.
    static func scoreSpawnWave(
        _ assertion: EvalCase.AgentLoopExpectations.SpawnWaveAssertion,
        transcript: AgentLoopTranscript
    ) -> (passed: Bool, note: String) {
        let calls = transcript.toolCalls.filter { $0.name == AgentLoopTranscript.delegationToolName }
        let rows = calls.compactMap(\.spawnCall)
        var failures: [String] = []

        // A structured wave assertion is never meaningful without a real
        // delegation. Do not let omitted `exactCallCount` turn every other
        // assertion into a vacuous pass.
        if calls.isEmpty {
            failures.append("no run_workflow delegation was observed")
        }
        if let exact = assertion.exactCallCount, calls.count != exact {
            failures.append("calls \(calls.count) != \(exact)")
        }
        if rows.count != calls.count {
            failures.append("structured results \(rows.count)/\(calls.count)")
        }

        let targets = rows.map { $0.target ?? "" }
        let succeeded = rows.filter(\.ok).count
        let failed = rows.count - succeeded
        // Order-sensitive; each expected entry is the agent name the
        // `workflow` argument carries.
        if let expected = assertion.expectedTargets {
            let matches =
                rows.count == expected.count
                && zip(rows, expected).allSatisfy { $0.addresses($1) }
            if !matches {
                failures.append("targets \(targets) != \(expected)")
            }
        }
        if let expected = assertion.expectedSucceeded, succeeded != expected {
            failures.append("succeeded \(succeeded) != \(expected)")
        }
        if let expected = assertion.expectedFailed, failed != expected {
            failures.append("failed \(failed) != \(expected)")
        }

        // Wave sizes: consecutive calls that share a model step.
        var waveSizes: [Int] = []
        var lastStep: Int?
        for call in calls {
            if let last = lastStep, last == call.step, !waveSizes.isEmpty {
                waveSizes[waveSizes.count - 1] += 1
            } else {
                waveSizes.append(1)
            }
            lastStep = call.step
        }
        if let expected = assertion.expectedWaveSizes, waveSizes != expected {
            failures.append("wave sizes \(waveSizes) != \(expected)")
        }

        if let expectedRows = assertion.expectedRows {
            if rows.count != expectedRows.count {
                failures.append("rows \(rows.count) != \(expectedRows.count)")
            }
            for (index, pair) in zip(rows, expectedRows).enumerated() {
                let (observed, expected) = pair
                if let value = expected.target, !observed.addresses(value) {
                    failures.append(
                        "row[\(index)].target \(String(describing: observed.target)) != \(value)"
                    )
                }
                if let value = expected.ok, observed.ok != value {
                    failures.append("row[\(index)].ok \(observed.ok) != \(value)")
                }
                if let value = expected.model, observed.model != value {
                    failures.append(
                        "row[\(index)].model \(String(describing: observed.model)) != \(value)"
                    )
                }
                if let value = expected.failureKind, observed.failureKind != value {
                    failures.append(
                        "row[\(index)].failureKind "
                            + "\(String(describing: observed.failureKind)) != \(value)"
                    )
                }
                if let exact = expected.summaryEquals, observed.summary != exact {
                    failures.append(
                        "row[\(index)].summary \(String(describing: observed.summary)) "
                            + "!= exact expected output \(exact.debugDescription)"
                    )
                }
                if let needles = expected.summaryContains {
                    let summary = observed.summary ?? ""
                    for needle in needles where !summary.contains(needle) {
                        failures.append("row[\(index)].summary missing '\(needle)'")
                    }
                }
                if let value = expected.hasSessionId,
                    (observed.sessionId?.isEmpty == false) != value
                {
                    failures.append(
                        "row[\(index)].session_id present=\(observed.sessionId != nil) != \(value)")
                }
                if let value = expected.continuesEarlierRow {
                    let earlierHandles = Set(
                        rows.prefix(index).compactMap { $0.sessionId?.lowercased() })
                    let continued = observed.continuedSessionId?.lowercased()
                    let observedContinues = continued.map(earlierHandles.contains) ?? false
                    if observedContinues != value {
                        failures.append(
                            "row[\(index)].continue=\(String(describing: observed.continuedSessionId)) "
                                + "reuses an earlier session_id: \(observedContinues) != \(value)")
                    }
                }
                if let value = expected.needsInput, (observed.needsInput ?? false) != value {
                    failures.append(
                        "row[\(index)].needs_input \(String(describing: observed.needsInput)) != \(value)")
                }
            }
        }

        let summary =
            "spawnWave calls=\(calls.count), targets=\(targets), "
            + "succeeded=\(succeeded), failed=\(failed), waveSizes=\(waveSizes), "
            + "childModels=\(rows.map(\.model))"
        if failures.isEmpty {
            return (true, "\(summary) — ok")
        }
        return (false, "\(summary) — \(failures.joined(separator: "; "))")
    }

    /// Scheduler-store outcome: a next-run row must exist for the eval
    /// agent. Reads the same store `schedule_next_run` wrote through, so
    /// a clamped-to-rejection call (daily cap, manual mode) fails here
    /// even though the tool call itself returned a success envelope.
    private static func scoreScheduledRun(
        _ assertion: EvalCase.AgentLoopExpectations.ScheduledRunAssertion,
        agentId: UUID?
    ) -> (passed: Bool, note: String) {
        guard let agentId else {
            return (
                false,
                "scheduledRun requires fixtures.agentCapabilities.selfSchedulingEnabled"
            )
        }
        let entry: NextRunEntry?
        do {
            entry = try LocalAgentBridge.shared.nextRun(agentId: agentId)
        } catch {
            return (false, "scheduledRun: scheduler store read failed: \(error.localizedDescription)")
        }
        guard let entry else {
            return (false, "scheduledRun: no next-run row landed in the scheduler store")
        }
        if let needle = assertion.instructionsContain,
            !entry.instructions.localizedCaseInsensitiveContains(needle)
        {
            return (
                false,
                "scheduledRun: instructions missing '\(needle)' (got: \(entry.instructions.prefix(120)))"
            )
        }
        return (
            true,
            "scheduledRun ok: scheduled_at=\(entry.scheduledAt) instructions=\(entry.instructions.prefix(80))"
        )
    }

    /// Post-run SQL check against the eval agent's database, through the
    /// same bridge the `db_*` tools write through.
    static func scoreDbState(
        _ assertion: EvalCase.AgentLoopExpectations.DbStateAssertion,
        agentId: UUID?
    ) -> (passed: Bool, note: String) {
        guard let agentId else {
            return (false, "dbState requires fixtures.agentCapabilities.dbEnabled")
        }
        let result: AgentQueryResult
        do {
            result = try LocalAgentBridge.shared.query(
                agentId: agentId,
                sql: assertion.sql,
                params: []
            )
        } catch {
            return (false, "dbState query failed (\(assertion.sql)): \(error.localizedDescription)")
        }
        if let floor = assertion.expectRowCountAtLeast, result.rows.count < floor {
            return (
                false,
                "dbState (\(assertion.sql)): \(result.rows.count) rows < required \(floor)"
            )
        }
        if let exact = assertion.expectRowCountEquals, result.rows.count != exact {
            return (
                false,
                "dbState (\(assertion.sql)): \(result.rows.count) rows != expected \(exact)"
            )
        }
        if let expectedColumns = assertion.expectColumns, result.columns != expectedColumns {
            return (
                false,
                "dbState (\(assertion.sql)): columns \(result.columns) != expected \(expectedColumns)"
            )
        }
        if let expected = assertion.expectFirstValue {
            guard let first = result.rows.first?.first else {
                return (false, "dbState (\(assertion.sql)): no rows, expected first value '\(expected)'")
            }
            let actual = canonicalSQLValueString(first)
            guard actual == expected else {
                return (
                    false,
                    "dbState (\(assertion.sql)): first value '\(actual)' != expected '\(expected)'"
                )
            }
        }
        if let expectedValues = assertion.expectValues {
            guard let firstRow = result.rows.first else {
                return (
                    false,
                    "dbState (\(assertion.sql)): no rows, expected values \(expectedValues)"
                )
            }
            guard firstRow.count >= expectedValues.count else {
                return (
                    false,
                    "dbState (\(assertion.sql)): row has \(firstRow.count) columns, "
                        + "expected at least \(expectedValues.count) values"
                )
            }
            for (index, expected) in expectedValues.enumerated() {
                let actual = canonicalSQLValueString(firstRow[index])
                guard actual == expected else {
                    return (
                        false,
                        "dbState (\(assertion.sql)): value[\(index)] '\(actual)' "
                            + "!= expected '\(expected)'"
                    )
                }
            }
        }
        return (true, "dbState ok (\(assertion.sql)): \(result.rows.count) rows")
    }

    /// Canonical string form for first-value comparisons: integers render
    /// without decimals, doubles drop a trailing `.0` so a SUM() that
    /// comes back as REAL still compares equal to "42".
    private static func canonicalSQLValueString(_ value: AgentSQLValue) -> String {
        switch value {
        case .null: return "null"
        case .integer(let n): return String(n)
        case .double(let d):
            if d == d.rounded(), abs(d) < 1e15 {
                return String(Int64(d))
            }
            return String(d)
        case .text(let s): return s
        case .blob: return "<blob>"
        case .bool(let b): return b ? "1" : "0"
        }
    }

    /// Failure-only forensics: error envelopes, the tool schema the model
    /// saw, the call-by-call trace (a bare name list can't distinguish
    /// "re-read the same file 6 times" from "walked 6 files once"), and
    /// every driver-staged notice.
    private static func appendFailureForensics(
        _ transcript: AgentLoopTranscript,
        into score: inout AgentLoopScore
    ) {
        for call in transcript.toolCalls where call.wasError {
            score.notes.append(
                "tool error: \(call.name)(\(call.arguments.prefix(160))) → \(call.resultPreview.prefix(200))"
            )
        }
        score.notes.append("tool schemas: [\(transcript.toolSchemaNames.joined(separator: ","))]")
        for (index, call) in transcript.toolCalls.enumerated() {
            let flags = [call.wasDeduped ? "deduped" : nil, call.wasError ? "error" : nil]
                .compactMap { $0 }
            let suffix = flags.isEmpty ? "" : " [\(flags.joined(separator: ","))]"
            score.notes.append("call[\(index)]\(suffix): \(call.name)(\(call.arguments.prefix(120)))")
        }
        for (index, notice) in transcript.notices.enumerated() {
            score.notes.append("notice[\(index)]: \(notice.prefix(160))")
        }
    }

    // MARK: - Outcome scoring

    /// Score one file assertion against `workspace` (the case temp dir
    /// for `files`, the agent home's host mount for `sandboxFiles` —
    /// `labelPrefix` keeps the report lines distinguishable).
    static func scoreFileAssertion(
        _ assertion: EvalCase.AgentLoopExpectations.FileAssertion,
        workspace: URL,
        labelPrefix: String = "file"
    ) -> (passed: Bool, note: String) {
        let url = workspace.appendingPathComponent(assertion.path)
        let exists = FileManager.default.fileExists(atPath: url.path)
        let shouldExist = assertion.exists ?? true

        if !shouldExist {
            return exists
                ? (false, "\(labelPrefix) '\(assertion.path)' exists but was expected absent")
                : (true, "\(labelPrefix) '\(assertion.path)' correctly absent")
        }
        guard exists else {
            return (false, "\(labelPrefix) '\(assertion.path)' missing")
        }
        guard assertion.contains != nil || assertion.equals != nil else {
            return (true, "\(labelPrefix) '\(assertion.path)' exists")
        }
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return (false, "\(labelPrefix) '\(assertion.path)' unreadable as UTF-8")
        }
        if let exact = assertion.equals {
            return contents == exact
                ? (true, "\(labelPrefix) '\(assertion.path)' equals expected contents")
                : (false, "\(labelPrefix) '\(assertion.path)' contents differ from expected")
        }
        if let needle = assertion.contains {
            let hit =
                assertion.caseInsensitive == true
                ? contents.range(of: needle, options: .caseInsensitive) != nil
                : contents.contains(needle)
            return hit
                ? (true, "\(labelPrefix) '\(assertion.path)' contains '\(needle)'")
                : (false, "\(labelPrefix) '\(assertion.path)' missing '\(needle)'")
        }
        return (true, "\(labelPrefix) '\(assertion.path)' exists")
    }

    private static func scoreCommandAssertion(
        _ assertion: EvalCase.AgentLoopExpectations.CommandAssertion,
        workspace: URL
    ) async -> (passed: Bool, note: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", assertion.command]
        process.currentDirectoryURL = workspace
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return (false, "command '\(assertion.command)' failed to launch: \(error.localizedDescription)")
        }
        // Off-main wait so a slow verification command can't wedge the
        // main-actor runner.
        let exitCode: Int32 = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus)
            }
        }
        if Int(exitCode) == assertion.expectExitCode {
            return (true, "command '\(assertion.command)' exited \(exitCode) as expected")
        }
        return (
            false,
            "command '\(assertion.command)' exited \(exitCode), expected \(assertion.expectExitCode)"
        )
    }
}
