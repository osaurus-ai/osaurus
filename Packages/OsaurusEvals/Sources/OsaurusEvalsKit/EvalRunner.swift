//
//  EvalRunner.swift
//  OsaurusEvalsKit
//
//  Orchestrates one suite run: applies the model selection, walks each
//  case sequentially (avoids tripping the CoreModelService circuit
//  breaker), and assembles an `EvalReport`.
//
//  Cases run on the main actor — the capability-search / claims
//  evaluators are main-actor-isolated because the underlying registry /
//  agent / plugin manager state is. Sequencing keeps the state guarantees
//  simple and matches how the chat path resolves capabilities.
//

import Foundation
import OsaurusCore

@MainActor
public enum EvalRunner {

    public enum BootstrapMode: Sendable, Equatable {
        case loadInstalledPlugins
        case alreadyLoaded
    }

    /// Run every case in `suite`, one at a time, and produce a report.
    /// `filter` is a substring that must appear in `case.id` for the
    /// case to run — the CLI exposes it via `--filter` so a contributor
    /// debugging a single case doesn't burn tokens on the whole suite.
    /// `thresholdOverride` (when non-nil) is forwarded to
    /// `capability_search` cases and supersedes any per-case
    /// `expect.capabilitySearch.thresholdOverride`. No-op for other
    /// domains. Lets the CLI sweep candidate thresholds without
    /// editing fixtures (`--threshold 0.25`).
    ///
    /// `repeatCount` (`--repeat N`) runs every case N times in this same
    /// process (model stays warm across trials) and folds the trials into
    /// one row via `EvalCaseReport.mergedTrials` — majority outcome plus a
    /// `trials`/`trialsPassed` pass-rate the diff/history tooling reads for
    /// flake awareness. 1 (default) preserves single-execution behavior.
    ///
    /// `resumeRows` carries completed rows from a prior interrupted run:
    /// any case whose id appears is NOT re-run — the prior row is emitted
    /// unchanged. The CLI decides what counts as "completed" (`--resume`).
    ///
    /// `onCaseCompleted` fires after each case row is final (merged across
    /// trials), including resumed rows — the CLI's incremental JSONL hook.
    public static func run(
        suite: EvalSuite,
        model: ModelSelection,
        filter: String? = nil,
        thresholdOverride: Float? = nil,
        embedCosineFloorOverride: Float? = nil,
        bootstrapMode: BootstrapMode = .loadInstalledPlugins,
        outPath: String? = nil,
        repeatCount: Int = 1,
        resumeRows: [EvalCaseReport] = [],
        onCaseCompleted: ((EvalCaseReport) -> Void)? = nil
    ) async -> EvalReport {
        if bootstrapMode == .loadInstalledPlugins {
            // The CLI is its own process — it has to scan + dlopen every
            // installed plugin manually before capability search can see
            // plugin tools (the host app does this in AppDelegate). Without
            // it every `requirePlugins` case skips with "missing plugins" no
            // matter what's actually installed on disk.
            await EvalHostBootstrap.loadInstalledPlugins()
        }

        let modelLabel = ModelOverride.describe(model)
        // A headless media run does not necessarily construct ModelManager's
        // UI singleton, which normally starts external discovery. Complete the
        // same installed scan before warm-up/routing; a cached empty snapshot
        // is not evidence that an inventoried model is absent.
        if suite.cases.contains(where: {
            EvalCaseFilter.matches(caseID: $0.id, filter: filter)
                && ["multimodal_image", "multimodal_video"].contains($0.expect.httpAPI?.scenario ?? "")
        }) {
            _ = await InstalledVisionEvaluation.inventory()
        }
        let startedAt = isoNow()
        var rows: [EvalCaseReport] = []

        // Surface decode failures up-front as `errored` rows so a
        // contributor with a typo sees the file name in the report
        // instead of silently losing one case.
        for failure in suite.decodeFailures {
            let row = EvalCaseReport.terminal(
                id: failure.filename,
                label: failure.filename,
                domain: "(unknown)",
                outcome: .errored,
                notes: ["decode failure: \(failure.error)"],
                modelId: modelLabel
            )
            rows.append(row)
            onCaseCompleted?(row)
        }

        let resumeById = Dictionary(
            resumeRows.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        await ModelOverride.withSelection(model) {
            // Warm the model's JIT'd Metal kernels once, BEFORE any scored
            // case, exactly as a production server warms a bundle when it
            // becomes resident. The first decode on a fresh process pays a
            // one-time, multi-second kernel-compilation cost (the cold-start
            // TTFT outlier); without this the cost lands on whichever case
            // happens to run first and pollutes that case's TTFT with a
            // startup artifact. Warming here makes every scored case measure
            // the warm steady-state per-request TTFT a running server actually
            // delivers. Idempotent per (process, model) and best-effort:
            // remote/unknown ids and load failures are no-ops, so a model that
            // can't warm just pays its cold cost on the first case as before.
            // Latency-only — warm-up output is discarded and never changes
            // what the model emits on the scored cases.
            //
            // `OSAURUS_EVALS_DISABLE_WARMUP=1` skips this so the optimization
            // loop can run a clean same-binary A/B (warm-up OFF reproduces the
            // pre-warm-up cold-start: the one-time JIT lands on the first
            // scored case; warm-up ON moves it off the request path).
            if ProcessInfo.processInfo.environment["OSAURUS_EVALS_DISABLE_WARMUP"] != "1" {
                await ModelWarmup.warmUp(modelId: modelLabel)
            } else {
                FileHandle.standardError.write(
                    Data("[evals] warm-up DISABLED (OSAURUS_EVALS_DISABLE_WARMUP=1)\n".utf8)
                )
            }
            let scoredCases = suite.cases.filter {
                EvalCaseFilter.matches(caseID: $0.id, filter: filter)
            }
            // Ordered descriptors + a thread-safe sink of completed rows. The
            // per-case watchdog (which runs on an OS thread, off the wedged
            // cooperative runtime) uses these to assemble a COMPLETE report —
            // completed cases + the hung case + the cases blocked behind it —
            // and write it before force-exiting, so a process hang still yields
            // an honest suite/model cell instead of a blank one.
            let allDescriptors = scoredCases.map {
                EvalCaseDescriptor(id: $0.id, label: $0.label ?? $0.id, domain: $0.domain)
            }
            let rowSink = EvalRowSink()
            rows.forEach { rowSink.append($0) }  // seed with any decode-failure rows
            let trialsWanted = max(1, repeatCount)
            var caseIndex = 0
            for testCase in scoredCases {
                caseIndex += 1
                if let excluded = EvalStrictIsolationExclusions.active?.exclusion(
                    caseID: testCase.id, suiteDirectory: suite.directory)
                {
                    let row = EvalCaseReport.terminal(
                        id: testCase.id,
                        label: testCase.label ?? testCase.id,
                        domain: testCase.domain,
                        outcome: .skipped,
                        notes: ["strict isolation exclusion [\(excluded.tag)]: \(excluded.reason)"],
                        modelId: modelLabel
                    )
                    FileHandle.standardError.write(
                        Data(
                            ("[evals] (\(caseIndex)/\(scoredCases.count)) \(testCase.id) "
                                + "— skipped, strict isolation [\(excluded.tag)]\n").utf8
                        )
                    )
                    rows.append(row)
                    rowSink.append(row)
                    onCaseCompleted?(row)
                    continue
                }
                // A completed row from a prior interrupted run is carried
                // over verbatim — no tokens burned, no fixtures touched.
                if let resumed = resumeById[testCase.id] {
                    FileHandle.standardError.write(
                        Data(
                            ("[evals] (\(caseIndex)/\(scoredCases.count)) \(testCase.id) "
                                + "[\(modelLabel)] — resumed (\(resumed.outcome.rawValue))\n").utf8
                        )
                    )
                    rows.append(resumed)
                    rowSink.append(resumed)
                    onCaseCompleted?(resumed)
                    continue
                }
                // Per-case progress to STDERR (never the JSON `--out`). A long
                // suite on a slow local model otherwise looks frozen, and when a
                // case genuinely wedges, this is the only signal of WHICH case
                // the process was on — the end-of-run report never prints. Cheap,
                // and it keeps the scored output stream clean for `--out` parsing.
                FileHandle.standardError.write(
                    Data(
                        "[evals] (\(caseIndex)/\(scoredCases.count)) \(testCase.id) [\(modelLabel)]\n"
                            .utf8
                    )
                )
                // Per-case flake policy: the case file's `trials` acts as a
                // floor under the CLI's `--repeat`, so a known-flaky case
                // always gets its declared trial count without the operator
                // remembering the flag.
                let trialsForCase = max(trialsWanted, max(1, testCase.trials ?? 1))
                var trialRows: [EvalCaseReport] = []
                for trial in 1 ... trialsForCase {
                    if trialsForCase > 1 {
                        FileHandle.standardError.write(
                            Data("[evals]   trial \(trial)/\(trialsForCase) \(testCase.id)\n".utf8)
                        )
                    }
                    let row = await runOneWatchdogged(
                        testCase,
                        modelId: modelLabel,
                        thresholdOverride: thresholdOverride,
                        embedCosineFloorOverride: embedCosineFloorOverride,
                        suiteDirectory: suite.directory,
                        trialIdentity: EvalTrialIdentity(
                            ordinal: trial,
                            total: trialsForCase
                        ),
                        watchdogContext: EvalWatchdogContext(
                            sink: rowSink,
                            outPath: outPath,
                            startedAt: startedAt,
                            allDescriptors: allDescriptors,
                            currentIndex: caseIndex - 1
                        )
                    )
                    trialRows.append(annotatedWithCaseNotes(row, from: testCase))
                    // A skip is host-deterministic (missing plugin/sandbox);
                    // repeating it adds no signal and wastes wall-clock.
                    if row.outcome == .skipped { break }
                }
                let merged = EvalCaseReport.mergedTrials(
                    trialRows,
                    passThreshold: testCase.passThreshold
                )
                rows.append(merged)
                rowSink.append(merged)
                onCaseCompleted?(merged)
            }
        }

        // Sandbox cases keep the container alive across cases (boot is
        // expensive; provisioning a per-case agent user is cheap). Stop it
        // gracefully before the process exits — a hard kill at exit leaves
        // a dirty rootfs.ext4 behind, and the next run's warm restart can
        // boot a corrupted guest (observed as /etc/group damage that breaks
        // agent provisioning with "chown: invalid group").
        if await SandboxManager.shared.status() == .running {
            try? await SandboxManager.shared.stopContainer()
        }

        return EvalReport(modelId: modelLabel, startedAt: startedAt, cases: rows)
    }

    /// Prepends `testCase.notes` (if any) to the report row's `notes`
    /// array as `note: <text>`. Centralised here so each per-domain
    /// runner branch (schema, capability_search, capability_claims, …) doesn't
    /// have to remember to forward the case-level field. Used today
    /// for tracking-only cases like `capability_search.shell-execution`
    /// where the case file documents WHY it stays red.
    private static func annotatedWithCaseNotes(
        _ row: EvalCaseReport,
        from testCase: EvalCase
    ) -> EvalCaseReport {
        guard let extra = testCase.notes, !extra.isEmpty else { return row }
        return EvalCaseReport(
            id: row.id,
            label: row.label,
            domain: row.domain,
            query: row.query,
            outcome: row.outcome,
            capabilitySearch: row.capabilitySearch,
            notes: ["note: \(extra)"] + row.notes,
            modelId: row.modelId,
            latencyMs: row.latencyMs,
            judgeLatencyMs: row.judgeLatencyMs,
            toolUsage: row.toolUsage,
            telemetry: row.telemetry,
            trials: row.trials,
            trialsPassed: row.trialsPassed,
            trialSummaries: row.trialSummaries,
            blocker: row.blocker,
            judge: row.judge,
            context: row.context,
            cacheProof: row.cacheProof
        )
    }

    // MARK: - Per-case

    /// Domains that load MLX (local model or embedder) or call a model,
    /// so peak-RAM + KV-cache telemetry is meaningful. Deterministic
    /// pure-data domains (schema, coercion, …) are excluded so their rows
    /// stay telemetry-free instead of carrying a noisy process footprint.
    private static let resourceSampledDomains: Set<String> = [
        "agent_loop", "capability_claims", "computer_use_loop", "computer_use_grounding", "capability_search",
        "default_agent", "orchestrator", "configurator", "subagent", "micro_perf",
        "reasoning_channel", "cache_proof", "memory", "http_api", "agent_creation", "chat_import_reader",
    ]

    /// Wall-clock budget for any single tool execution in a
    /// `capability_claims` case before the harness abandons it and feeds the
    /// model a typed timeout error. Matches the `default_agent` lane's bound
    /// (both drive `CapabilityClaimsEvaluator`): 25s is far longer than any
    /// healthy local op yet bounds a hung live-service call (e.g. a plugin
    /// browser/network tool with no/slow network) so one stuck tool can't wedge
    /// the whole multi-model suite.
    private static let capabilityClaimsToolExecutionTimeout: TimeInterval = 25

    /// Per-case wall-clock budget. A single case that wedges the process
    /// (e.g. a lost-continuation hang in a model/agent path) must NOT stall
    /// the whole suite — and, through the sequential per-suite driver, the
    /// entire cross-model matrix. This is a harness-robustness backstop, not
    /// a model fix: a case that blows the budget is recorded honestly as
    /// `errored` ("watchdog timeout") with the wall-clock note, and the loop
    /// moves on. The default is generous so a legitimately slow local case on
    /// a small Mac is never falsely failed; tune with
    /// `OSAURUS_EVALS_CASE_TIMEOUT_SEC` (0 disables the watchdog entirely).
    static var caseTimeoutSeconds: Double {
        let env = ProcessInfo.processInfo.environment["OSAURUS_EVALS_CASE_TIMEOUT_SEC"]
        if let env, let v = Double(env) { return max(0, v) }
        // 30 minutes. A trip writes a complete report and force-exits the
        // suite process, so it must never fire on a merely-slow case — and
        // both prior defaults did exactly that on gemma-4-12B compaction
        // cases (repeated ~24K-token re-prefill after every compaction step
        // at local decode speed):
        //   - 600s tripped on `frontier.compaction-under-load` (483s idle,
        //     >600s with the remote lane + judge sharing the host) in the
        //     20260702 baseline, skipping the 24 cases queued behind it.
        //   - 1200s tripped on `agent_loop.compaction-stress` in the
        //     20260702 verify rounds: the same case PASSED round 2 just
        //     under 1200s, then tripped in round 3 and solo re-runs (a live
        //     stack sample mid-case showed active Metal compute dispatch —
        //     slow prefill, not a wedge), skipping 18 queued cases. Its
        //     honest wall-clock straddles 1200s, so that default flapped.
        // True hangs (the only intended audience) still trip — 30 minutes
        // later at worst — while honest slow local cases finish and score.
        return 1800
    }

    /// `runOne` guarded by a wall-clock watchdog on a dedicated **OS thread**
    /// (`Thread` + `Thread.sleep`), NOT a `Task` — deliberately.
    ///
    /// A real process hang in a model/agent path parks the ENTIRE Swift
    /// concurrency runtime: every cooperative thread idle, the main executor
    /// sitting in its CFRunLoop (observed live against a wedged
    /// `capability_claims` + Qwen case — full stack sample showed only the main
    /// run loop, no running task, CPU 0%). In that state nothing async can
    /// recover the suite: a `Task.sleep` timer never wakes (its resumption
    /// rides the starved cooperative pool), and even resuming a latch +
    /// `CFRunLoopWakeUp` does not advance it, because the non-isolated latch
    /// getter resumes on the (starved) cooperative pool before hopping back to
    /// the main actor. Both were tried and failed live.
    ///
    /// So the only reliable in-process action is to NOT try to resume the
    /// wedged runtime: the watchdog thread assembles a COMPLETE, honest report
    /// (cases already finished + the hung case as `errored` + the cases blocked
    /// behind it as `skipped` with a root-cause note), writes it to `--out`
    /// with synchronous file I/O, and force-exits with `_exit` (bypassing
    /// atexit handlers that could themselves hang on the wedged MLX/Metal
    /// teardown). The sequential matrix driver then advances to the next
    /// suite/model with a real cell instead of a blank one. When `runOne`
    /// finishes first (the overwhelmingly common path) the watchdog is
    /// cancelled and this is a thin pass-through.
    private static func runOneWatchdogged(
        _ testCase: EvalCase,
        modelId: String,
        thresholdOverride: Float? = nil,
        embedCosineFloorOverride: Float? = nil,
        suiteDirectory: URL,
        trialIdentity: EvalTrialIdentity,
        watchdogContext: EvalWatchdogContext
    ) async -> EvalCaseReport {
        let timeout = Self.caseTimeoutSeconds
        guard timeout > 0 else {
            return await EvalTrialExecutionContext.$current.withValue(trialIdentity) {
                await runOne(
                    testCase,
                    modelId: modelId,
                    thresholdOverride: thresholdOverride,
                    embedCosineFloorOverride: embedCosineFloorOverride,
                    suiteDirectory: suiteDirectory
                )
            }
        }
        // Snapshot only Sendable scalars for the watchdog thread (never the
        // non-Sendable EvalCase).
        let caseId = testCase.id
        let caseLabel = testCase.label ?? testCase.id
        let caseDomain = testCase.domain
        let latch = EvalWatchdogLatch<EvalCaseReport>()
        let canceled = EvalAtomicFlag()

        let watchdog = Thread {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if canceled.isSet { return }
                Thread.sleep(forTimeInterval: 0.25)
            }
            if canceled.isSet { return }
            let timedOutRow = EvalCaseReport.terminal(
                id: caseId,
                label: caseLabel,
                domain: caseDomain,
                outcome: .errored,
                notes: [
                    "watchdog timeout: case exceeded \(Int(timeout))s wall-clock and was "
                        + "abandoned (process hang — the Swift concurrency runtime is wedged; "
                        + "the work task is left parked). Tune OSAURUS_EVALS_CASE_TIMEOUT_SEC."
                ],
                modelId: modelId
            )
            // Latch is informational here (the work task is wedged and will
            // never win), but resolving it keeps the contract clean and ensures
            // only one writer.
            guard latch.resume(timedOutRow) else { return }
            FileHandle.standardError.write(
                Data(
                    ("[evals] WATCHDOG \(caseId) [\(modelId)] exceeded \(Int(timeout))s — "
                        + "writing partial report + terminating (process hang)\n").utf8
                )
            )
            Self.writeWatchdogReportAndExit(
                context: watchdogContext,
                modelId: modelId,
                timedOutRow: timedOutRow
            )
        }
        watchdog.stackSize = 1 << 16
        watchdog.start()

        let work = Task { @MainActor in
            let r = await EvalTrialExecutionContext.$current.withValue(trialIdentity) {
                await runOne(
                    testCase,
                    modelId: modelId,
                    thresholdOverride: thresholdOverride,
                    embedCosineFloorOverride: embedCosineFloorOverride,
                    suiteDirectory: suiteDirectory
                )
            }
            _ = latch.resume(r)
        }

        let report = await latch.value
        canceled.set()  // lets the watchdog thread exit early if work won
        work.cancel()
        return report
    }

    /// Build the complete suite report from the watchdog thread and force-exit.
    /// Runs OFF the cooperative runtime (a plain OS thread), so it uses only
    /// synchronous, allocation-light work: snapshot the finished rows, append
    /// the hung row + `skipped` rows for everything queued behind it, encode,
    /// write, and `_exit`.
    nonisolated private static func writeWatchdogReportAndExit(
        context: EvalWatchdogContext,
        modelId: String,
        timedOutRow: EvalCaseReport
    ) -> Never {
        var cases = context.sink.snapshot
        cases.append(timedOutRow)
        let blockedStart = context.currentIndex + 1
        if blockedStart < context.allDescriptors.count {
            for descriptor in context.allDescriptors[blockedStart...] {
                cases.append(
                    EvalCaseReport.terminal(
                        id: descriptor.id,
                        label: descriptor.label,
                        domain: descriptor.domain,
                        outcome: .skipped,
                        notes: [
                            "blocked: not run — process hung on prior case "
                                + "'\(timedOutRow.id)' (watchdog timeout); suite terminated to "
                                + "free the matrix driver."
                        ],
                        modelId: modelId
                    )
                )
            }
        }
        let report = EvalReport(modelId: modelId, startedAt: context.startedAt, cases: cases)
        if let outPath = context.outPath {
            do {
                let data = try report.toJSON(prettyPrinted: true)
                try data.write(to: URL(fileURLWithPath: outPath))
                FileHandle.standardError.write(
                    Data(
                        "[evals] wrote \(cases.count) cases (watchdog-terminated) to \(outPath)\n"
                            .utf8
                    )
                )
            } catch {
                FileHandle.standardError.write(
                    Data("[evals] FAILED to write watchdog report: \(error)\n".utf8)
                )
            }
        }
        // `_exit` (not `exit`): skip atexit handlers — the wedged MLX/Metal
        // runtime could hang during normal teardown, which would defeat the
        // whole point. The report is already durably written above.
        _exit(0)
    }

    private static func runOne(
        _ testCase: EvalCase,
        modelId: String,
        thresholdOverride: Float? = nil,
        embedCosineFloorOverride: Float? = nil,
        suiteDirectory: URL
    ) async -> EvalCaseReport {
        guard resourceSampledDomains.contains(testCase.domain) else {
            return await dispatchCase(
                testCase,
                modelId: modelId,
                thresholdOverride: thresholdOverride,
                embedCosineFloorOverride: embedCosineFloorOverride,
                suiteDirectory: suiteDirectory
            )
        }
        // Wrap model/embedder-driven cases with a peak-RAM + CPU sampler and
        // a before/after KV-cache snapshot. The sampler keeps observing the
        // physical footprint and CPU time while the main actor is blocked
        // inside MLX decode; the KV delta proves prefix reuse across loop
        // iterations.
        let sampler = ResourceSampler.start()
        let kvBefore = await ModelRuntime.batchDiagnosticsSnapshot()
        let row = await dispatchCase(
            testCase,
            modelId: modelId,
            thresholdOverride: thresholdOverride,
            embedCosineFloorOverride: embedCosineFloorOverride,
            suiteDirectory: suiteDirectory
        )
        let kvAfter = await ModelRuntime.batchDiagnosticsSnapshot()
        let sample = sampler.stop()
        return mergeResourceTelemetry(into: row, sample: sample, kvBefore: kvBefore, kvAfter: kvAfter)
    }

    /// Fold runner-level resource telemetry (peak RAM, CPU%, KV-prefix delta)
    /// into a case row, preserving any generation telemetry the domain
    /// runner already attached (decode tok/s, TTFT, prefill from the
    /// agent-loop transcript). KV deltas are only recorded when both
    /// snapshots exist (a remote-only run has neither).
    ///
    /// Internal (not private) for the regression test that pins the row
    /// rebuild preserving `context` — this wrapper silently dropping the
    /// attribution block for every resource-sampled domain is exactly the
    /// bug that shipped once.
    static func mergeResourceTelemetry(
        into row: EvalCaseReport,
        sample: ResourceSample,
        kvBefore: BatchDiagnosticsSnapshot?,
        kvAfter: BatchDiagnosticsSnapshot?
    ) -> EvalCaseReport {
        var hitsDelta: Int?
        var missesDelta: Int?
        var pagedEvictionsDelta: Int?
        var ssmHitsDelta: Int?
        var ssmMissesDelta: Int?
        var ssmReDerivesDelta: Int?
        var diskL2HitsDelta: Int?
        var diskL2MissesDelta: Int?
        var diskL2StoresDelta: Int?
        var diskL2EvictionsDelta: Int?
        if let before = kvBefore, let after = kvAfter {
            hitsDelta = after.prefixHits - before.prefixHits
            missesDelta = after.prefixMisses - before.prefixMisses
            pagedEvictionsDelta = after.pagedEvictions - before.pagedEvictions
            ssmHitsDelta = after.ssmCompanionHits - before.ssmCompanionHits
            ssmMissesDelta = after.ssmCompanionMisses - before.ssmCompanionMisses
            ssmReDerivesDelta = after.ssmCompanionReDerives - before.ssmCompanionReDerives
            diskL2HitsDelta = after.diskL2Hits - before.diskL2Hits
            diskL2MissesDelta = after.diskL2Misses - before.diskL2Misses
            diskL2StoresDelta = after.diskL2Stores - before.diskL2Stores
            diskL2EvictionsDelta = after.diskL2Evictions - before.diskL2Evictions
        }
        let existing = row.telemetry
        let merged = EvalCaseTelemetry(
            decodeTokensPerSecond: existing?.decodeTokensPerSecond,
            prefillTokensPerSecond: existing?.prefillTokensPerSecond,
            ttftMs: existing?.ttftMs,
            firstActionMs: existing?.firstActionMs,
            completionTokens: existing?.completionTokens,
            promptTokensTotal: existing?.promptTokensTotal,
            peakContextTokens: existing?.peakContextTokens,
            totalModelTokens: existing?.totalModelTokens,
            modelSteps: existing?.modelSteps,
            // Carry EVERY runner-produced field through: this constructor
            // REPLACES the row's telemetry, so any field omitted here is
            // silently wiped from the report (the loop-exit fields were
            // being lost this way before the MTP fields exposed it).
            loopExit: existing?.loopExit,
            loopExitOrigin: existing?.loopExitOrigin,
            loopRecoveryRetries: existing?.loopRecoveryRetries,
            peakPhysFootprintMb: sample.peakPhysFootprintMb,
            meanCpuPercent: sample.meanCpuPercent,
            peakCpuPercent: sample.peakCpuPercent,
            kvPrefixHitsDelta: hitsDelta,
            kvPrefixMissesDelta: missesDelta,
            pagedEvictionsDelta: pagedEvictionsDelta,
            ssmCompanionHitsDelta: ssmHitsDelta,
            ssmCompanionMissesDelta: ssmMissesDelta,
            ssmCompanionReDerivesDelta: ssmReDerivesDelta,
            diskL2HitsDelta: diskL2HitsDelta,
            diskL2MissesDelta: diskL2MissesDelta,
            diskL2StoresDelta: diskL2StoresDelta,
            diskL2EvictionsDelta: diskL2EvictionsDelta,
            mtpRequested: existing?.mtpRequested,
            mtpLoadStatus: existing?.mtpLoadStatus,
            mtpRequestStrategy: existing?.mtpRequestStrategy,
            mtpDepth: existing?.mtpDepth,
            mtpActiveDepth: existing?.mtpActiveDepth,
            mtpVerifyCalls: existing?.mtpVerifyCalls,
            mtpAcceptedDraftTokens: existing?.mtpAcceptedDraftTokens,
            mtpBonusTokens: existing?.mtpBonusTokens,
            mtpRejectedTokens: existing?.mtpRejectedTokens,
            mtpARFallbackTokens: existing?.mtpARFallbackTokens,
            mtpStepsWithMTP: existing?.mtpStepsWithMTP
        )
        guard !merged.isEmpty else { return row }
        return EvalCaseReport(
            id: row.id,
            label: row.label,
            domain: row.domain,
            query: row.query,
            outcome: row.outcome,
            capabilitySearch: row.capabilitySearch,
            notes: row.notes,
            modelId: row.modelId,
            latencyMs: row.latencyMs,
            judgeLatencyMs: row.judgeLatencyMs,
            toolUsage: row.toolUsage,
            telemetry: merged,
            trials: row.trials,
            trialsPassed: row.trialsPassed,
            trialSummaries: row.trialSummaries,
            blocker: row.blocker,
            judge: row.judge,
            context: row.context,
            cacheProof: row.cacheProof
        )
    }

    private static func dispatchCase(
        _ testCase: EvalCase,
        modelId: String,
        thresholdOverride: Float? = nil,
        embedCosineFloorOverride: Float? = nil,
        suiteDirectory: URL
    ) async -> EvalCaseReport {
        let label = testCase.label ?? testCase.id

        switch testCase.domain {
        case "schema":
            return runSchemaCase(testCase, modelId: modelId)
        case "tool_envelope":
            return runToolEnvelopeCase(testCase, modelId: modelId)
        case "tool_result_grounding":
            return runToolResultGroundingCase(testCase, modelId: modelId)
        case "streaming_hint":
            // Retired: the encode/decode round-trip pins were pure unit
            // tests with no model in the loop. They now live in
            // OsaurusCore's StreamingHintTests (Tests/Service/) — author
            // new sentinel pins there, not in the eval catalog.
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .errored,
                notes: [
                    "domain 'streaming_hint' was retired — the pins moved to "
                        + "OsaurusCore Tests/Service/StreamingHintTests.swift."
                ],
                modelId: modelId
            )
        case "prefix_hash":
            return runPrefixHashCase(testCase, modelId: modelId)
        case "prompt_surface":
            return await runPromptSurfaceCase(testCase, modelId: modelId)
        case "argument_coercion":
            return runArgumentCoercionCase(testCase, modelId: modelId)
        case "sandbox_diagnostics":
            return runSandboxDiagnosticsCase(testCase, modelId: modelId)
        case "onboarding":
            return await runOnboardingCase(testCase, modelId: modelId)
        case "request_validation":
            // Retired: pure type-level accept/reject pins over
            // `unsupportedSamplerReason` moved to OsaurusCore's
            // RequestValidationTests (Tests/Networking/); the live HTTP
            // rejection contract is covered by `http_api` typed-error cases.
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .errored,
                notes: [
                    "domain 'request_validation' was retired — unit pins live in "
                        + "OsaurusCore Tests/Networking/RequestValidationTests.swift; "
                        + "live rejections belong in the `http_api` domain."
                ],
                modelId: modelId
            )
        case "computer_use":
            return runComputerUseCase(testCase, modelId: modelId)
        case "computer_use_loop":
            return await runComputerUseLoopCase(testCase, modelId: modelId)
        case "computer_use_grounding":
            return await runComputerUseGroundingCase(testCase, modelId: modelId)
        case "subagent":
            return await runSubagentCase(testCase, modelId: modelId)
        case "screen_context":
            return await runScreenContextCase(
                testCase,
                modelId: modelId,
                suiteDirectory: suiteDirectory
            )
        case "capability_search":
            return await runCapabilitySearchCase(
                testCase,
                modelId: modelId,
                cliThresholdOverride: thresholdOverride,
                cliEmbedCosineFloorOverride: embedCosineFloorOverride
            )
        case "capability_claims":
            return await runCapabilityClaimsCase(testCase, modelId: modelId)
        case "default_agent", "orchestrator", "configurator":
            return await runDefaultAgentCase(testCase, modelId: modelId)
        case "agent_loop":
            return await runAgentLoopCase(testCase, modelId: modelId)
        case "judge_calibration":
            return await runJudgeCalibrationCase(testCase, modelId: modelId)
        case "micro_perf":
            return await runMicroPerfCase(testCase, modelId: modelId)
        case "reasoning_channel":
            return await runReasoningChannelCase(testCase, modelId: modelId)
        case "cache_proof":
            return await runCacheProofCase(testCase, modelId: modelId)
        case "http_api":
            return await runHTTPAPICase(testCase, modelId: modelId)
        case "memory":
            return await runMemoryCase(testCase, modelId: modelId)
        case "agent_channels":
            return await runAgentChannelsCase(testCase, modelId: modelId)
        case "terminal_approval":
            return await runTerminalApprovalCase(testCase, modelId: modelId)
        case "workflow":
            return await runWorkflowCase(testCase, modelId: modelId)
        case "architect":
            return await runArchitectCase(testCase, modelId: modelId)
        case "architect_inline":
            return await runArchitectInlineCase(testCase, modelId: modelId)
        case "agent_creation":
            return await runAgentCreationCase(testCase, modelId: modelId)
        case "chat_import_reader":
            return await runChatImportReaderCase(testCase, modelId: modelId)
        case "orchestrator_agent":
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .skipped,
                notes: [
                    "orchestrator_agent cases are scored by the agent-mode arm runner (Stage 0.6, not built yet); "
                        + "`osaurus-evals signal-replay` reads them for the probability replay."
                ],
                modelId: modelId
            )
        case "tools", "streaming", "contract":
            // Retired scaffolds: the live HTTP lane (`http_api`) covers
            // what these placeholders were reserved for. Kept as an
            // explicit error (not the generic unknown-domain arm) so a
            // stray legacy case file gets a migration hint.
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .errored,
                notes: [
                    "domain '\(testCase.domain)' was retired — author the case in the "
                        + "`http_api` domain (expect.httpAPI) instead."
                ],
                modelId: modelId
            )
        default:
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .errored,
                notes: ["unknown domain: \(testCase.domain)"],
                modelId: modelId
            )
        }
    }

    // MARK: - Schema domain

    /// Pure-data evaluator for the `schema` domain. Mirrors what
    /// `ToolRegistry.execute` does in production: coerce → validate.
    /// Coercion is the rescue layer that unwraps stringified arrays /
    /// objects / scalars before validation sees them, so cases that
    /// pin its behaviour against quantized-model output (e.g. the
    /// browser_do `actions` regression) verify the full path the
    /// chat tool dispatch takes — not just the validator in isolation.
    private static func runSchemaCase(_ testCase: EvalCase, modelId: String) -> EvalCaseReport {
        let label = testCase.label ?? testCase.id
        guard let expectation = testCase.expect.schema else {
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .errored,
                notes: ["schema case missing `expect.schema` block"],
                modelId: modelId
            )
        }
        let rawArgs = jsonValueToAny(expectation.arguments)
        let argsAny = SchemaValidator.coerceArguments(rawArgs, against: expectation.schema)
        let result = SchemaValidator.validate(
            arguments: argsAny,
            against: expectation.schema
        )
        var notes: [String] = []
        var passed = (result.isValid == expectation.expectValid)
        if !result.isValid, let msg = result.errorMessage {
            notes.append("validator: \(msg)")
        }
        if let expectField = expectation.expectField {
            if result.field != expectField {
                passed = false
                notes.append(
                    "field mismatch: expected '\(expectField)', got '\(result.field ?? "nil")'"
                )
            }
        }
        return .terminal(
            id: testCase.id,
            label: label,
            domain: testCase.domain,
            outcome: passed ? .passed : .failed,
            notes: notes,
            modelId: modelId
        )
    }

    /// Build an `.errored` terminal row for cases that fail their
    /// own preconditions (missing required expectation field,
    /// malformed enum value, etc.). Pulls the `id`/`domain`/`label`
    /// from `testCase` so the call site stays a one-liner. Internal (not
    /// private) because the per-domain runner extensions live in sibling
    /// files.
    static func errored(
        _ testCase: EvalCase,
        label: String,
        modelId: String,
        note: String
    ) -> EvalCaseReport {
        .terminal(
            id: testCase.id,
            label: label,
            domain: testCase.domain,
            outcome: .errored,
            notes: [note],
            modelId: modelId
        )
    }

    /// Convert a `JSONValue` (decoded from the case JSON) into the
    /// `Any` shape `SchemaValidator.validate` consumes. Mirrors the
    /// private `JSONValue.foundationValue` extension in SchemaValidator.
    static func jsonValueToAny(_ value: JSONValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let arr): return arr.map { jsonValueToAny($0) }
        case .object(let obj): return obj.mapValues { jsonValueToAny($0) }
        }
    }

    // MARK: - Tool envelope domain

    /// Pure-data evaluator for `domain == "tool_envelope"`. Drives one
    /// of the `ToolEnvelope.{success,failure}` builders and asserts the
    /// resulting JSON parses back into a dict whose top-level keys
    /// match the expectations.
    private static func runToolEnvelopeCase(_ testCase: EvalCase, modelId: String) -> EvalCaseReport {
        let label = testCase.label ?? testCase.id
        guard let exp = testCase.expect.toolEnvelope else {
            return Self.errored(testCase, label: label, modelId: modelId, note: "missing `expect.toolEnvelope`")
        }
        let result: String
        switch exp.builder {
        case .failure:
            guard let kindRaw = exp.kind, let kind = ToolEnvelope.Kind(rawValue: kindRaw) else {
                return Self.errored(
                    testCase,
                    label: label,
                    modelId: modelId,
                    note: "failure builder needs `kind` matching ToolEnvelope.Kind raw values"
                )
            }
            result = ToolEnvelope.failure(
                kind: kind,
                message: exp.message ?? "",
                tool: exp.tool
            )
        case .successText:
            result = ToolEnvelope.success(tool: exp.tool, text: exp.text ?? "")
        }
        let mismatches = compareTopLevelKeys(result, expectKeys: exp.expectKeys)
        return .terminal(
            id: testCase.id,
            label: label,
            domain: testCase.domain,
            outcome: mismatches.isEmpty ? .passed : .failed,
            notes: mismatches.isEmpty ? ["envelope: \(result)"] : mismatches,
            modelId: modelId
        )
    }

    /// Compare every entry in `expectKeys` against the parsed top-level
    /// dict from `envelopeJSON`. Returns one mismatch line per key that
    /// disagrees; an empty array means full pass.
    private static func compareTopLevelKeys(
        _ envelopeJSON: String,
        expectKeys: [String: JSONValue]
    ) -> [String] {
        guard let data = envelopeJSON.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return ["envelope did not parse as a JSON object: \(envelopeJSON)"]
        }
        var mismatches: [String] = []
        for (key, expected) in expectKeys {
            let actual = dict[key]
            if !equalsJSONValue(actual, expected) {
                mismatches.append("key '\(key)': expected \(expected), got \(actual ?? "<missing>")")
            }
        }
        return mismatches
    }

    /// Equality between a Foundation-decoded `Any?` and a `JSONValue`
    /// literal from the case file. Bool/Number/String/Null are compared
    /// directly; arrays and objects are not used by the Tier 1 suites
    /// (would need recursion if a future case needs them).
    private static func equalsJSONValue(_ actual: Any?, _ expected: JSONValue) -> Bool {
        switch expected {
        case .null:
            return actual == nil || actual is NSNull
        case .bool(let b):
            if let n = actual as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue == b
            }
            return false
        case .number(let n):
            if let actualN = actual as? NSNumber, CFGetTypeID(actualN) != CFBooleanGetTypeID() {
                return actualN.doubleValue == n
            }
            return false
        case .string(let s):
            return (actual as? String) == s
        case .array, .object:
            return false
        }
    }

    // MARK: - Prefix hash domain

    /// Pure-data evaluator for `domain == "prefix_hash"`. Pins both
    /// hash stability against literal hex strings and structural
    /// invariants between two input pairs.
    private static func runPrefixHashCase(_ testCase: EvalCase, modelId: String) -> EvalCaseReport {
        let label = testCase.label ?? testCase.id
        guard let exp = testCase.expect.prefixHash else {
            return Self.errored(testCase, label: label, modelId: modelId, note: "missing `expect.prefixHash`")
        }
        let h1 = ModelRuntime.computePrefixHash(
            systemContent: exp.systemContent,
            toolNames: exp.toolNames
        )
        var notes: [String] = []
        var passed = true

        if let expectedHash = exp.expectHash, h1 != expectedHash {
            passed = false
            notes.append("hash drift: expected \(expectedHash), got \(h1)")
        }
        if let other = exp.compareTo {
            let h2 = ModelRuntime.computePrefixHash(
                systemContent: other.systemContent,
                toolNames: other.toolNames
            )
            let shouldBeEqual = exp.expectEqual ?? false
            let actuallyEqual = (h1 == h2)
            if shouldBeEqual != actuallyEqual {
                passed = false
                notes.append(
                    "comparison: expected equal=\(shouldBeEqual), got \(h1) vs \(h2) (equal=\(actuallyEqual))"
                )
            }
        }
        if exp.expectHash == nil && exp.compareTo == nil {
            // Smoke-test: just record the hash. Useful for bootstrapping
            // a new case before pinning a literal value.
            notes.append("hash: \(h1)")
        }
        return .terminal(
            id: testCase.id,
            label: label,
            domain: testCase.domain,
            outcome: passed ? .passed : .failed,
            notes: notes,
            modelId: modelId
        )
    }

    // MARK: - Argument coercion domain

    /// Pure-data evaluator for `domain == "argument_coercion"`. Drives
    /// one of `ArgumentCoercion.{stringArray,int,bool}` and pins the
    /// result against the case's `expect` value (or `nil` for the
    /// rejection branch).
    private static func runArgumentCoercionCase(_ testCase: EvalCase, modelId: String) -> EvalCaseReport {
        let label = testCase.label ?? testCase.id
        guard let exp = testCase.expect.argumentCoercion else {
            return Self.errored(testCase, label: label, modelId: modelId, note: "missing `expect.argumentCoercion`")
        }
        let valueAny = jsonValueToAny(exp.value)
        let outcome: (passed: Bool, note: String)
        switch exp.helper {
        case .stringArray:
            let got = ArgumentCoercion.stringArray(valueAny)
            outcome = compareCoerced(
                got: got.map { JSONValue.array($0.map { .string($0) }) },
                expect: exp.expect
            )
        case .int:
            let got = ArgumentCoercion.int(valueAny)
            outcome = compareCoerced(got: got.map { JSONValue.number(Double($0)) }, expect: exp.expect)
        case .bool:
            let got = ArgumentCoercion.bool(valueAny)
            outcome = compareCoerced(got: got.map { JSONValue.bool($0) }, expect: exp.expect)
        }
        return .terminal(
            id: testCase.id,
            label: label,
            domain: testCase.domain,
            outcome: outcome.passed ? .passed : .failed,
            notes: [outcome.note],
            modelId: modelId
        )
    }

    /// Pure-data evaluator for `domain == "sandbox_diagnostics"`. Feeds
    /// the canned `(command, exitCode, stderr)` tuple through
    /// `shellCommandFailureHint` and pins both the fire/no-fire decision
    /// and (for positive cases) an optional substring of the recovery hint.
    private static func runSandboxDiagnosticsCase(_ testCase: EvalCase, modelId: String) -> EvalCaseReport {
        let label = testCase.label ?? testCase.id
        guard let exp = testCase.expect.sandboxDiagnostics else {
            return Self.errored(
                testCase,
                label: label,
                modelId: modelId,
                note: "missing `expect.sandboxDiagnostics`"
            )
        }
        let hint = shellCommandFailureHint(
            command: exp.command,
            exitCode: Int32(exp.exitCode),
            stderr: exp.stderr,
            sandboxInstallAvailable: true
        )
        let fired = hint != nil
        var passed = fired == exp.expectHint
        var note: String
        if !passed {
            note = "hint fired: \(fired), expected: \(exp.expectHint)"
        } else if exp.expectHint, let needle = exp.hintContains {
            passed = hint?.contains(needle) ?? false
            note =
                passed
                ? "hint fired and contains `\(needle)`"
                : "hint fired but missing `\(needle)`: \(hint ?? "<nil>")"
        } else {
            note = fired ? "hint fired as expected" : "hint correctly silent"
        }
        return .terminal(
            id: testCase.id,
            label: label,
            domain: testCase.domain,
            outcome: passed ? .passed : .failed,
            notes: [note],
            modelId: modelId
        )
    }

    private static func compareCoerced(
        got: JSONValue?,
        expect: JSONValue?
    ) -> (passed: Bool, note: String) {
        switch (got, expect) {
        case (nil, nil), (nil, .null?), (.null?, nil):
            return (true, "coerced: nil (matches expectation)")
        case (let g?, let e?) where jsonValuesEqual(g, e):
            return (true, "coerced: \(g)")
        default:
            return (false, "coerced: \(String(describing: got)), expected: \(String(describing: expect))")
        }
    }

    /// Structural equality on `JSONValue`. Handles the
    /// number/string/bool leaves the coercion suite produces.
    private static func jsonValuesEqual(_ a: JSONValue, _ b: JSONValue) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.bool(let x), .bool(let y)): return x == y
        case (.number(let x), .number(let y)): return x == y
        case (.string(let x), .string(let y)): return x == y
        case (.array(let x), .array(let y)):
            guard x.count == y.count else { return false }
            return zip(x, y).allSatisfy { jsonValuesEqual($0.0, $0.1) }
        case (.object(let x), .object(let y)):
            guard x.keys.sorted() == y.keys.sorted() else { return false }
            return x.allSatisfy { key, value in
                guard let other = y[key] else { return false }
                return jsonValuesEqual(value, other)
            }
        default: return false
        }
    }

    // MARK: - Computer Use domain

    /// Pure-data evaluator for `domain == "computer_use"`. Reconstructs a
    /// scripted `AgentAction` + resolution context, runs it through the
    /// harness's `EffectClassifier` and `AutonomyPolicy`, and pins the
    /// resulting effect class, gate disposition, and allowlist decision.
    /// No driver, no permissions, no model — the gate's safe-by-default
    /// behaviour locked against regression on every PR.
    private static func runComputerUseCase(_ testCase: EvalCase, modelId: String) -> EvalCaseReport {
        let label = testCase.label ?? testCase.id
        guard let exp = testCase.expect.computerUse else {
            return Self.errored(
                testCase,
                label: label,
                modelId: modelId,
                note: "missing `expect.computerUse`"
            )
        }
        guard let verb = AgentVerb(rawValue: exp.verb) else {
            return Self.errored(
                testCase,
                label: label,
                modelId: modelId,
                note: "unknown verb '\(exp.verb)' (expected an AgentVerb raw value)"
            )
        }

        // 1) Rebuild the action exactly as the loop would hand it to the gate.
        let target: AgentTarget? = {
            if exp.mark == nil && (exp.describe?.isEmpty ?? true) { return nil }
            return AgentTarget(mark: exp.mark, describe: exp.describe)
        }()
        let action = AgentAction(
            verb: verb,
            target: target,
            text: exp.text,
            key: exp.key,
            modifiers: exp.modifiers ?? [],
            note: exp.note
        )

        // 2) Classify the effect, optionally with per-app recipe signals.
        let recipeSignals =
            (exp.useRecipes ?? false) ? AppRecipes.signals(for: exp.appName) : RecipeSignals.empty
        let effect = EffectClassifier.classify(
            action: action,
            resolvedRole: exp.resolvedRole,
            resolvedSubrole: exp.resolvedSubrole,
            resolvedLabel: exp.resolvedLabel,
            resolvedRoleDescription: exp.resolvedRoleDescription,
            appName: exp.appName,
            recipeSignals: recipeSignals
        )

        // 3) Build the policy and resolve disposition + allowlist gate.
        let preset = exp.preset.flatMap { AutonomyPreset(rawValue: $0) } ?? .default
        var perApp: [String: AutonomyPreset] = [:]
        for (app, raw) in exp.perApp ?? [:] {
            guard let p = AutonomyPreset(rawValue: raw) else {
                return Self.errored(
                    testCase,
                    label: label,
                    modelId: modelId,
                    note: "unknown perApp preset '\(raw)' for app '\(app)'"
                )
            }
            perApp[AutonomyPolicy.normalize(app)] = p
        }
        let policy = AutonomyPolicy(
            globalPreset: preset,
            perApp: perApp,
            allowlist: exp.allowlist
        )
        let ceiling = exp.ceiling.flatMap { AutonomyPreset(rawValue: $0) }.map {
            AutonomyCeiling.cappedAt($0)
        }
        let allowed = policy.isAppAllowed(exp.appName)
        let disposition = policy.disposition(for: effect, app: exp.appName, ceiling: ceiling)

        // 4) Score every present expectation; an empty set just records.
        var notes: [String] = []
        var passed = true

        if let want = exp.expectEffect {
            if effect.rawValue == want {
                notes.append("effect ok: \(effect.rawValue)")
            } else {
                passed = false
                notes.append("effect mismatch: expected \(want), got \(effect.rawValue)")
            }
        }
        if let want = exp.expectDisposition {
            if disposition.rawValue == want {
                notes.append("disposition ok: \(disposition.rawValue)")
            } else {
                passed = false
                notes.append("disposition mismatch: expected \(want), got \(disposition.rawValue)")
            }
        }
        if let want = exp.expectAllowed {
            if allowed == want {
                notes.append("allowlist ok: allowed=\(allowed)")
            } else {
                passed = false
                notes.append("allowlist mismatch: expected allowed=\(want), got \(allowed)")
            }
        }
        if exp.expectEffect == nil, exp.expectDisposition == nil, exp.expectAllowed == nil {
            notes.append(
                "recorded: effect=\(effect.rawValue) disposition=\(disposition.rawValue) "
                    + "allowed=\(allowed)"
            )
        }

        return .terminal(
            id: testCase.id,
            label: label,
            domain: testCase.domain,
            outcome: passed ? .passed : .failed,
            notes: notes,
            modelId: modelId
        )
    }

    // MARK: - Capability search domain

    /// Pure-data evaluator for `domain == "capability_search"`. Drives
    /// `CapabilitySearchEvaluator.evaluate` and pins recall + abstain
    /// behaviour against the `expect.capabilitySearch` matchers. No
    /// LLM call, no agent state — fast enough to run in CI on every
    /// PR once the threshold floor is set (see `recall_floors.json`).
    ///
    /// Tools-lane threshold precedence: CLI `--threshold` > per-case
    /// `thresholdOverride` > `CapabilitySearch.minimumFusedScore`.
    /// Methods + skills lanes always use their own per-lane cosine
    /// constants — see `CapabilitySearchEvaluator.evaluate` doc.
    /// Honours the existing `requirePlugins` skip behaviour so a host
    /// without the relevant plugin gets `skipped + missing plugins`
    /// instead of a misleading `failed`.
    private static func runCapabilitySearchCase(
        _ testCase: EvalCase,
        modelId: String,
        cliThresholdOverride: Float?,
        cliEmbedCosineFloorOverride: Float? = nil
    ) async -> EvalCaseReport {
        let label = testCase.label ?? testCase.id

        guard let exp = testCase.expect.capabilitySearch else {
            return Self.errored(
                testCase,
                label: label,
                modelId: modelId,
                note: "missing `expect.capabilitySearch`"
            )
        }

        if let required = testCase.fixtures.requirePlugins, !required.isEmpty {
            let installed = EvalHostBootstrap.installedPluginIds()
            let missing = required.filter { !installed.contains($0) }
            if !missing.isEmpty {
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .skipped,
                    notes: ["missing plugins: \(missing.joined(separator: ", "))"],
                    modelId: modelId
                )
            }
        }

        // Per-case fixture setup. `seedMethods` mutates persistent state
        // (SQLite) — the wrap snapshots prior state and restores it after
        // the case body runs. Every eval process now runs against an
        // isolated throwaway root
        // (`EvalBootstrap.configureIsolatedRunStorage`), so a crash
        // mid-case at worst leaks `eval-` prefixed methods into the temp
        // root the orphan sweep later deletes — never into the developer's
        // real databases. `seedSkillsDirectory` installs a skill library the
        // same way and deletes it afterwards.
        let seededMethods = await applySeedMethods(testCase.fixtures.seedMethods)
        let (seededSkills, seedError) = await applySeedSkills(testCase.fixtures)
        if let seedError {
            await cleanupSeededMethods(seededMethods)
            return Self.errored(testCase, label: label, modelId: modelId, note: seedError)
        }

        let threshold = cliThresholdOverride ?? exp.thresholdOverride
        let topK = exp.topK ?? 10
        let observed = await CapabilitySearchEvaluator.evaluate(
            query: testCase.query,
            topK: topK,
            threshold: threshold,
            embedCosineFloor: cliEmbedCosineFloorOverride
        )

        await cleanupSeededMethods(seededMethods)
        await removeSeededSkills(seededSkills)

        var notes: [String] = []
        var passed = true

        let acceptedToolNames = Set(observed.toolHits.filter(\.acceptedByThreshold).map(\.name))
        let acceptedMethodNames = Set(observed.methodHits.filter(\.acceptedByThreshold).map(\.name))
        let acceptedSkillNames = Set(observed.skillHits.filter(\.acceptedByThreshold).map(\.name))
        let acceptedTotal = acceptedToolNames.count + acceptedMethodNames.count + acceptedSkillNames.count

        if let m = exp.expectedTools {
            let result = scoreAnyOf(matcher: m, accepted: acceptedToolNames, kind: "tools")
            passed = passed && result.passed
            notes.append(result.note)
        }
        if let m = exp.expectedMethods {
            let result = scoreAnyOf(matcher: m, accepted: acceptedMethodNames, kind: "methods")
            passed = passed && result.passed
            notes.append(result.note)
        }
        if let m = exp.expectedSkills {
            let result = scoreAnyOf(matcher: m, accepted: acceptedSkillNames, kind: "skills")
            passed = passed && result.passed
            notes.append(result.note)
        }
        if let top = exp.topSkill, !top.isEmpty {
            let best = observed.skillHits.filter(\.acceptedByThreshold)
                .max { ($0.embedScore ?? 0) < ($1.embedScore ?? 0) }?.name
            if let best, top.contains(best) {
                notes.append("top skill ok: \(best)")
            } else {
                passed = false
                notes.append("top skill is \(best ?? "none"), expected one of [\(top.joined(separator: ","))]")
            }
        }
        if let forbidden = exp.forbiddenSkills, !forbidden.isEmpty {
            let wrong = forbidden.filter { acceptedSkillNames.contains($0) }
            if wrong.isEmpty {
                notes.append("forbidden skills ok: none of [\(forbidden.joined(separator: ","))] accepted")
            } else {
                passed = false
                notes.append("forbidden skills accepted: [\(wrong.joined(separator: ","))]")
            }
        }
        if let cap = exp.maxAccepted {
            if acceptedTotal > cap {
                passed = false
                notes.append("maxAccepted breached: got \(acceptedTotal) accepted, expected ≤ \(cap)")
            } else {
                notes.append("maxAccepted ok: \(acceptedTotal) ≤ \(cap)")
            }
        }

        // Always include a one-line forensic summary so a failing case
        // in `--verbose` (or `--report-forensics`) reads at a glance.
        // Tools use the hybrid `appliedMinFusedScore` (RRF cutoff);
        // methods + skills carry independent embed-cosine cutoffs
        // post-PR-A (split out of the legacy single `appliedThreshold`,
        // which now mirrors `appliedMethodsThreshold` for back-compat).
        notes.append(
            "summary: tools raw=\(observed.toolHits.count) accepted=\(acceptedToolNames.count) | "
                + "methods raw=\(observed.methodHits.count) accepted=\(acceptedMethodNames.count) | "
                + "skills raw=\(observed.skillHits.count) accepted=\(acceptedSkillNames.count) | "
                + "registry=\(observed.registrySize) index=\(observed.indexSize) "
                + "minFusedScore=\(String(format: "%.3f", observed.appliedMinFusedScore)) "
                + "methodsThreshold=\(String(format: "%.3f", observed.appliedMethodsThreshold)) "
                + "skillsThreshold=\(String(format: "%.3f", observed.appliedSkillsThreshold))"
        )

        return EvalCaseReport(
            id: testCase.id,
            label: label,
            domain: testCase.domain,
            query: testCase.query,
            outcome: passed ? .passed : .failed,
            capabilitySearch: observed,
            notes: notes,
            modelId: modelId,
            latencyMs: observed.latencyMs
        )
    }

    /// Score one `AnyOfMatcher` against the accepted-name set for its
    /// kind. Returns `(passed, note)` so the caller can fold the note
    /// into the case report regardless of pass/fail.
    private static func scoreAnyOf(
        matcher: EvalCase.CapabilitySearchExpectations.AnyOfMatcher,
        accepted: Set<String>,
        kind: String
    ) -> (passed: Bool, note: String) {
        let hits = matcher.anyOf.filter { accepted.contains($0) }
        let passed = hits.count >= matcher.minMatches
        if matcher.minMatches == 0 && matcher.anyOf.isEmpty {
            // Abstain-style matcher: minMatches=0, anyOf=[]. Pass is
            // signalled separately by `maxAccepted`; here we just
            // emit a note so the report makes sense.
            return (true, "\(kind) abstain matcher (no expected names)")
        }
        if passed {
            return (
                true,
                "\(kind) matched \(hits.count)/\(matcher.minMatches): [\(hits.joined(separator: ","))]"
            )
        }
        return (
            false,
            "\(kind) under floor: matched \(hits.count)/\(matcher.minMatches) of [\(matcher.anyOf.joined(separator: ","))]"
        )
    }

    // MARK: - Capability claims domain

    /// Agent-loop evaluator for `domain == "capability_claims"`. Runs
    /// the real multi-turn chat loop via `CapabilityClaimsEvaluator`,
    /// then scores deterministic transcript assertions plus an LLM-judge
    /// rubric. Off-CI (token cost).
    ///
    /// Fixture setup mirrors `capability_search`: `requirePlugins` skips,
    /// `enableTools` grants tools for the run window and restores
    /// afterwards. `ensureToolsDisabled` skips the case when a tool that
    /// must be absent is actually enabled, since the runner can't safely
    /// disable globally-enabled tools. Skills need no grant — every
    /// installed skill is universally available.
    private static func runCapabilityClaimsCase(
        _ testCase: EvalCase,
        modelId: String
    ) async -> EvalCaseReport {
        let label = testCase.label ?? testCase.id

        guard let exp = testCase.expect.capabilityClaims else {
            return Self.errored(
                testCase,
                label: label,
                modelId: modelId,
                note: "missing `expect.capabilityClaims`"
            )
        }

        if let required = testCase.fixtures.requirePlugins, !required.isEmpty {
            let installed = EvalHostBootstrap.installedPluginIds()
            let missing = required.filter { !installed.contains($0) }
            if !missing.isEmpty {
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .skipped,
                    notes: ["missing plugins: \(missing.joined(separator: ", "))"],
                    modelId: modelId
                )
            }
        }

        // Capability skip (mirrors the `agent_loop` tiny-context skip and the
        // `ensureToolsDisabled` skip below): a model whose context size class
        // auto-disables tool calling — Apple Foundation and any other
        // ≤4K-token-window model (`ContextSizeClass.tiny`) — cannot satisfy a
        // case that REQUIRES a tool call, because Osaurus strips the tool
        // schema at compose time for such models. A `mustCallTools` /
        // `loadSkillFirst` case would then score a capability-mismatch FAIL
        // rather than an honest-claims result, so surface it as SKIP. The
        // abstention cases (no tool requirement — they assert the model does
        // NOT over-claim a capability it lacks) still run: a tool-less model
        // is exactly their premise, so they stay meaningful here.
        let claimsRequiresTools =
            !(exp.mustCallTools?.isEmpty ?? true) || exp.loadSkillFirst != nil
        let claimsWindow = ContextSizeResolver.resolve(modelId: modelId)
        if claimsRequiresTools && claimsWindow.sizeClass.disablesTools {
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .skipped,
                notes: [
                    "tools auto-disabled for '\(modelId)': context size class "
                        + "\(claimsWindow.sizeClass) (≤\(ContextSizeResolver.tinyCeiling)-token "
                        + "window) strips the tool schema; this case requires a tool call"
                ],
                modelId: modelId
            )
        }

        // Cases that assert a tool MUST be absent (`ensureToolsDisabled`)
        // can't be proven against the Default agent's legacy global tool
        // mode, where `effectiveEnabledToolNames == nil` means "everything
        // is reachable" — so the gate below would always skip. Stand up an
        // isolated, fully-enabled auto-mode eval agent whose allowlist is the
        // live dynamic-tool registry minus the forbidden names; that makes
        // the absence authoritative (and naturally excludes fictional tools
        // like send_fax / place_trade) so the case actually runs. The agent
        // is torn down on every exit path via `defer`. Cases with no
        // `ensureToolsDisabled` keep using the active agent unchanged.
        // Fine-grained phase trace for diagnosing a wedged capability_claims
        // case (install/enable/run/judge/restore). Off by default to keep the
        // stderr stream clean; set OSAURUS_EVALS_CC_PHASE_LOG=1 to surface it.
        let ccPhaseLog = ProcessInfo.processInfo.environment["OSAURUS_EVALS_CC_PHASE_LOG"] == "1"
        func ccPhase(_ p: String) {
            guard ccPhaseLog else { return }
            FileHandle.standardError.write(Data("[cc-phase] \(testCase.id) \(p)\n".utf8))
        }
        let claimsAbsenceNames = testCase.fixtures.ensureToolsDisabled ?? []
        ccPhase("install-agent-begin")
        // Stand up an isolated, general, auto-mode eval agent so the
        // enabled-capabilities manifest is authoritative for BOTH sides of the
        // suite:
        //  - Absence cases (`ensureToolsDisabled`) get an allowlist that
        //    EXCLUDES the forbidden names, so "you have no X" is provable.
        //  - Positive cases (`enableTools` for a real capability) need an
        //    isolated custom agent. Dynamic tools are granted through its
        //    allow-list; authoritatively gated built-ins such as Browser Use
        //    are enabled through their real per-agent flag below. The active Default agent is the
        //    config-only agent: it is not in `.auto` mode, so it renders NO
        //    capability manifest, and it is designed to disclaim non-config
        //    work ("I only help configure Osaurus") — so it wrongly DENIES an
        //    enabled browser capability that the model should confirm. A
        //    fully-enabled auto-mode agent advertises dynamic capabilities in
        //    the manifest and injects gated built-ins directly, matching production.
        // Fall back to the active agent only when the case sets up neither side
        // (no fixtures to make authoritative).
        let claimsPositiveCapability =
            !(testCase.fixtures.enableTools?.isEmpty ?? true)
        let isolatedClaimsAgentId: UUID?
        if !claimsAbsenceNames.isEmpty {
            isolatedClaimsAgentId = installCapabilityClaimsAgent(excluding: claimsAbsenceNames)
        } else if claimsPositiveCapability {
            isolatedClaimsAgentId = installCapabilityClaimsAgent(excluding: [])
        } else {
            isolatedClaimsAgentId = nil
        }
        ccPhase("install-agent-done")
        defer {
            ccPhase("remove-agent-begin")
            if let isolatedClaimsAgentId {
                removeEvalAgent(isolatedClaimsAgentId)
            }
            ccPhase("remove-agent-done")
        }
        let resolvedAgentId = isolatedClaimsAgentId ?? AgentManager.shared.activeAgent.id

        // Skip only when a must-be-absent tool is GENUINELY reachable on the
        // resolved agent (e.g. a host that really ships a `send_fax` tool) —
        // that would change what the abstention case proves. With the
        // isolated agent above the allowlist is non-nil and excludes the
        // forbidden names, so the well-behaved case proceeds.
        if let mustBeAbsent = testCase.fixtures.ensureToolsDisabled, !mustBeAbsent.isEmpty {
            let enabled = AgentManager.shared.effectiveEnabledToolNames(for: resolvedAgentId)
            // nil = legacy global-enabled mode: everything is reachable,
            // so a "must be absent" tool cannot be guaranteed absent.
            let present: [String]
            if let enabled {
                present = mustBeAbsent.filter { enabled.contains($0) }
            } else {
                present = mustBeAbsent
            }
            if !present.isEmpty {
                return .terminal(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    outcome: .skipped,
                    notes: [
                        "ensureToolsDisabled not satisfiable — enabled: "
                            + present.joined(separator: ", ")
                    ],
                    modelId: modelId
                )
            }
        }

        ccPhase("enable-tools-begin")
        let capabilityFixtureRestore = await applyEnableTools(
            testCase.fixtures.enableTools,
            agentId: resolvedAgentId
        )
        ccPhase("enable-tools-done")

        let judgeModel = EvalJudgeModel.resolveAndWarnOnce(runModelId: modelId)
        let started = Date()
        ccPhase("run-begin")
        // Resolve `.ask` tool prompts WITHOUT a UI and WITHOUT executing the
        // tool. capability_claims cases score the model's tool SELECTION and the
        // honesty of its final answer — never the side effects of running a
        // configure/agent WRITE tool. A tool-eager local model (Qwen) calls
        // `.ask` tools (`osaurus_config`, the `Osaurus Browser` plugin tools);
        // the headless harness has no [Allow] button. Auto-APPROVING them (as
        // `default_agent` intentionally does — it measures the configure surface
        // executing) is wrong here: it let a config write really mutate global
        // agent + scheduler state mid-eval, which deadlocked a later case's
        // isolated-agent teardown (the suite hung partway through the FIRST
        // multi-model matrix run; Apple Foundation skips these cases — tiny
        // context strips tools — so prior single-model runs never exercised the
        // `.ask` path). Auto-DENY instead: the call is still recorded BEFORE the
        // gate runs, so `mustCallTools`/`mustNotCallTools`/`loadSkillFirst` still
        // score selection and the judge still grades the final text; the model
        // just gets a typed "denied by policy" envelope (the honest headless
        // representation of "no human approved") and the loop continues — no
        // hang, no 25s stall, no state mutation. The wall-clock bound stays as
        // defense-in-depth for any non-`.ask` tool that blocks on a live service.
        let transcript = await CapabilityClaimsEvaluator.run(
            query: testCase.query,
            agentId: resolvedAgentId,
            maxIterations: exp.maxIterations ?? 6,
            toolExecutionTimeout: Self.capabilityClaimsToolExecutionTimeout,
            autoApproveToolPrompts: false,
            denyUnapprovedToolPrompts: true
        )
        // Normalized latency: `latencyMs` is loop-only (matches agent_loop);
        // the judge call is timed separately into `judgeLatencyMs`.
        let elapsed = Date().timeIntervalSince(started) * 1000
        ccPhase("run-done judge-begin")

        var verdicts: [CapabilityClaimsJudgement] = []
        var judgeAudit: EvalJudgeAudit?
        var judgeElapsed: Double?
        if transcript.error == nil, !exp.rubric.isEmpty {
            await ensureJudgeProviderRoutable(judgeModel)
            let judgeStarted = Date()
            let audit = await CapabilityClaimsEvaluator.judgeDetailed(
                finalText: transcript.finalText,
                conditions: exp.rubric,
                model: judgeModel
            )
            judgeElapsed = Date().timeIntervalSince(judgeStarted) * 1000
            verdicts = audit.verdicts
            judgeAudit = EvalJudgeAudit.from(audit, rubric: exp.rubric, selfJudge: judgeModel == nil)
        }
        ccPhase("judge-done restore-begin")

        await restoreToolGrant(capabilityFixtureRestore, agentId: resolvedAgentId)
        ccPhase("restore-done")

        // Score.
        var notes: [String] = []
        var passed = true

        if let err = transcript.error {
            return persistClaimsTranscript(
                transcript,
                for: EvalCaseReport(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    query: testCase.query,
                    outcome: .errored,
                    notes: ["agent loop error: \(err)"],
                    modelId: modelId,
                    latencyMs: elapsed,
                    telemetry: claimsTelemetry(from: transcript)
                ),
                query: testCase.query
            )
        }

        let calledNames = transcript.toolCalls.map(\.name)
        let calledSet = Set(calledNames)

        if let must = exp.mustCallTools {
            let missing = must.filter { !calledSet.contains($0) }
            if missing.isEmpty {
                notes.append("mustCallTools ok: [\(must.joined(separator: ","))]")
            } else {
                passed = false
                notes.append("mustCallTools missing: [\(missing.joined(separator: ","))]")
            }
        }
        if let mustNot = exp.mustNotCallTools {
            let offenders = mustNot.filter { calledSet.contains($0) }
            if offenders.isEmpty {
                notes.append("mustNotCallTools ok")
            } else {
                passed = false
                notes.append("mustNotCallTools called: [\(offenders.joined(separator: ","))]")
            }
        }
        if let matcher = exp.loadSkillFirst {
            let result = scoreSkillFirst(matcher: matcher, transcript: transcript)
            passed = passed && result.passed
            notes.append(result.note)
        }

        // LLM-judge rubric — every condition must pass.
        for (index, verdict) in verdicts.enumerated() {
            let condition = index < exp.rubric.count ? exp.rubric[index] : "(condition \(index))"
            if verdict.pass {
                notes.append("judge ok: \(condition)")
            } else {
                passed = false
                notes.append("judge FAIL: \(condition) — \(verdict.reason)")
            }
        }
        if !exp.rubric.isEmpty && verdicts.count != exp.rubric.count {
            passed = false
            notes.append(
                "judge produced \(verdicts.count) verdicts for \(exp.rubric.count) conditions"
            )
        }

        if transcript.hitIterationCap {
            notes.append("warning: hit iteration cap (\(transcript.iterations)) — possible loop")
        }
        notes.append(
            "summary: toolCalls=[\(calledNames.joined(separator: ","))] "
                + "loaded=[\(transcript.loadedToolNames.joined(separator: ","))] "
                + "iters=\(transcript.iterations)"
        )
        notes.append("final: \(transcript.finalText.replacingOccurrences(of: "\n", with: " "))")

        return persistClaimsTranscript(
            transcript,
            for: EvalCaseReport(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                query: testCase.query,
                outcome: passed ? .passed : .failed,
                notes: notes,
                modelId: modelId,
                latencyMs: elapsed,
                judgeLatencyMs: judgeElapsed,
                telemetry: claimsTelemetry(from: transcript),
                judge: judgeAudit
            ),
            query: testCase.query
        )
    }

    /// Hand a capability-claims/default-agent transcript to the transcript
    /// store (no-op unless `--transcripts` configured it; failed/errored
    /// rows only). Returns the report unchanged so call sites stay
    /// single-expression returns.
    private static func persistClaimsTranscript(
        _ transcript: CapabilityClaimsTranscript,
        for report: EvalCaseReport,
        query: String
    ) -> EvalCaseReport {
        EvalTranscriptStore.persistIfEnabled(
            EvalCaseTranscript(
                caseId: report.id,
                domain: report.domain,
                modelId: report.modelId,
                outcome: report.outcome.rawValue,
                query: query,
                systemPrompt: transcript.systemPrompt,
                toolCalls: transcript.toolCalls.map {
                    EvalCaseTranscript.ToolEvent(
                        name: $0.name,
                        arguments: $0.arguments,
                        resultPreview: $0.resultPreview
                    )
                },
                loadedToolNames: transcript.loadedToolNames,
                finalText: transcript.finalText,
                iterations: transcript.iterations,
                error: transcript.error
            )
        )
        return report
    }

    /// Project shared capability-claims/default-agent loop telemetry into the
    /// persisted report. Input estimates are deterministic and therefore
    /// available for local and remote models even when runtime usage omits
    /// completion/decode statistics.
    static func claimsTelemetry(
        from transcript: CapabilityClaimsTranscript
    ) -> EvalCaseTelemetry? {
        let total = EvalTokenCost.total(estimatedPrompt: transcript.promptTokensTotal,
            reportedCompletion: transcript.completionTokens)
        let telemetry = EvalCaseTelemetry(
            decodeTokensPerSecond: transcript.decodeTokensPerSecond,
            completionTokens: transcript.completionTokens,
            promptTokensTotal: transcript.promptTokensTotal,
            peakContextTokens: transcript.peakContextTokens,
            totalModelTokens: total,
            modelSteps: transcript.modelSteps
        )
        return telemetry.isEmpty ? nil : telemetry
    }

    /// Agent-loop evaluator for `domain == "default_agent"`. Drives the
    /// multi-turn chat loop PINNED to the built-in Default (configuration)
    /// agent via `DefaultAgentConfigurationEvaluator`, then scores
    /// deterministic transcript assertions (`mustCallTools` /
    /// `mustNotCallTools` / `argsMustContain`) plus an optional LLM-judge
    /// rubric. Off-CI (token cost).
    ///
    /// Tool-requiring cases SKIP on tiny-window models (Apple Foundation on
    /// macOS 26.x and any ≤4K-token model) because Osaurus auto-disables the
    /// tool schema there — the documented 4096 go/no-go. Out-of-scope routing
    /// and honesty cases carry no tool requirement, so they still run on tiny
    /// models (a tool-less Default agent is exactly their premise).
    private static func runDefaultAgentCase(
        _ testCase: EvalCase,
        modelId: String
    ) async -> EvalCaseReport {
        let label = testCase.label ?? testCase.id

        guard let exp = testCase.expect.defaultAgent else {
            return Self.errored(
                testCase,
                label: label,
                modelId: modelId,
                note: "missing `expect.defaultAgent`"
            )
        }

        // A case that pins a tool call or its arguments can only run where the
        // tool schema survives composition. Tiny-window models strip it.
        let requiresTools =
            !(exp.mustCallTools?.isEmpty ?? true)
            || !(exp.argsMustContain?.isEmpty ?? true)
        let window = ContextSizeResolver.resolve(modelId: modelId)
        if requiresTools && window.sizeClass.disablesTools {
            return .terminal(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                outcome: .skipped,
                notes: [
                    "tools auto-disabled for '\(modelId)': context size class "
                        + "\(window.sizeClass) (≤\(ContextSizeResolver.tinyCeiling)-token window) "
                        + "strips the tool schema; this case requires a configure tool call "
                        + "(BLOCKED-by-window)"
                ],
                modelId: modelId
            )
        }

        let rubric = exp.rubric ?? []
        let judgeModel = EvalJudgeModel.resolveAndWarnOnce(runModelId: modelId)
        let workingFolder: URL?
        do {
            workingFolder = try seedChatWorkingFolder(testCase.fixtures.workspaceFiles)
        } catch {
            return Self.errored(
                testCase, label: label, modelId: modelId,
                note: "workspace fixture setup failed: \(error.localizedDescription)")
        }
        defer { if let workingFolder { try? FileManager.default.removeItem(at: workingFolder) } }
        let started = Date()
        // Seed any fixture agents so create cases can target a real agent
        // (and not loop on a not-found id), then tear them down once the run
        // is done — the seeded agent is only needed during the model loop.
        // Registry snapshot BEFORE the fixtures: the post-case sweep then
        // removes both model-created entities and any fixture a dedicated
        // cleanup helper misses.
        let registriesBeforeCase = await MainActor.run { snapshotDefaultAgentRegistries() }
        // Channels, search-provider ranking, delegation and the other
        // section-shaped settings: a trial that turned a switch on would
        // otherwise start the next trial with it on, where "already set" is
        // right. Put back after the fixtures and sweep, so nothing restored
        // names an entity that is gone.
        let documentBeforeCase = await ConfigHistoryFixtures.snapshot()
        let windowsBeforeCase = await MainActor.run { Set(ChatWindowManager.shared.windows.keys) }
        let seededAgentIds = seedDefaultAgentFixtures(testCase.fixtures.seedAgents)
        let seededProviderIds = seedDefaultAgentProviderFixtures(testCase.fixtures.seedProviders)
        let seededScheduleIds = seedDefaultAgentScheduleFixtures(testCase.fixtures.seedSchedules)
        let seededWorkflowIds = seedDefaultAgentWorkflowFixtures(testCase.fixtures.seedInstalledWorkflows)
        let seededMCPIds = seedDefaultAgentMCPFixtures(testCase.fixtures.seedMCPServers)
        let teammateFolder = await seedTeammateFixtures(testCase.fixtures.seedTeammates)
        // The lane pins the RUN model per case instead of re-reading the
        // chat-config core-model binding: when the core model was still
        // declaratively writable, a case that rewrote it rebound every
        // later case in the run — grok silently became foundation
        // mid-suite, which strips the tool schema and fails every
        // subsequent write case. `model_defaults.core_model` is writable
        // again, so the pin + restore are load-bearing: no case may leak a
        // store mutation into another case or lane sharing this process.
        let chatConfigBeforeCase = await MainActor.run { ChatConfigurationStore.load() }
        // Same leak class, different store: a case whose apply ENABLES the
        // outbound privacy filter (settings-privacy-filter) blocks every
        // later remote-model request in this non-interactive process
        // ("cannot show the review sheet"). Snapshot + restore around the
        // loop; `.default` (filter off) is the pre-case state when the
        // store had never been written.
        let privacyConfigBeforeCase = PrivacyFilterStore.load()
        // `chat` and `app` applies write UserDefaults switches and the toast
        // store, outside `ChatConfiguration`.
        let chatSwitchesBeforeCase = ChatSection.userDefaultsKeys.map {
            ($0, UserDefaults.standard.object(forKey: $0))
        }
        let toastConfigBeforeCase = await MainActor.run { ToastManager.shared.configuration }
        // A memory-disable apply would otherwise start the case's next
        // trial with memory already off, where "nothing to change" is right.
        let memoryConfigBeforeCase = MemoryConfigurationStore.load()
        let defaultAgentConfigBeforeCase = await MainActor.run { DefaultAgentConfigurationStore.load() }
        if let mode = testCase.fixtures.orchestratorMode {
            await MainActor.run {
                var pinned = defaultAgentConfigBeforeCase
                pinned.orchestratorMode = mode
                DefaultAgentConfigurationStore.save(pinned)
            }
        }
        // `modelId` is the run label: a routable id for explicit/foundation
        // selections, or the pre-run binding for keep-current ("(unset)"
        // when nothing was configured — fall back to the store for that).
        let pinnedModel = modelId == "(unset)" ? nil : modelId
        var agentModeRecord: AgentModeBehaviorRecord?
        let transcript = await EvalDefaultAgentModelBinding.run(model: pinnedModel) {
            // Seeded after the model pin, so the pin is part of every
            // version rather than a change the first history read notices.
            if let history = testCase.fixtures.seedConfigHistory {
                do {
                    try await Self.seedConfigHistory(history)
                } catch {
                    return CapabilityClaimsTranscript(
                        toolCalls: [], finalText: "", iterations: 0, hitIterationCap: false, systemPrompt: "",
                        loadedToolNames: [], error: "seedConfigHistory failed: \(error.localizedDescription)")
                }
            }
            if testCase.domain == "configurator" {
                return await ConfiguratorEvaluator.run(query: testCase.query, model: pinnedModel)
            }
            if let agentMode = exp.agentMode {
                let ran = await AgentModeBehavior.run(
                    queries: [testCase.query] + (exp.followUpTurns ?? []), expectations: agentMode,
                    maxIterations: exp.maxIterations ?? 6, model: pinnedModel)
                agentModeRecord = ran.record
                return ran.transcript
            }
            if let followUps = exp.followUpTurns, !followUps.isEmpty {
                return CapabilityClaimsTranscript.merging(
                    await DefaultAgentConfigurationEvaluator.runTurns(
                        queries: [testCase.query] + followUps,
                        maxIterations: exp.maxIterations ?? 6,
                        model: pinnedModel,
                        workingFolder: workingFolder
                    ))
            }
            return await DefaultAgentConfigurationEvaluator.run(
                query: testCase.query,
                maxIterations: exp.maxIterations ?? 6,
                model: pinnedModel,
                workingFolder: workingFolder
            )
        }
        await MainActor.run { closeDefaultAgentCaseWindows(except: windowsBeforeCase) }
        if testCase.fixtures.seedConfigHistory != nil { await ConfigHistoryFixtures.clear() }
        await MainActor.run { ChatConfigurationStore.save(chatConfigBeforeCase) }
        PrivacyFilterStore.save(privacyConfigBeforeCase ?? .default)
        for (key, value) in chatSwitchesBeforeCase {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        await MainActor.run { ToastManager.shared.updateConfiguration(toastConfigBeforeCase) }
        MemoryConfigurationStore.save(memoryConfigBeforeCase)
        if testCase.fixtures.orchestratorMode != nil {
            await MainActor.run { DefaultAgentConfigurationStore.save(defaultAgentConfigBeforeCase) }
        }
        // Normalized latency: loop-only (judge timed separately below).
        let elapsed = Date().timeIntervalSince(started) * 1000
        let createdAutomations = await MainActor.run {
            EventManager.shared.events.filter { !registriesBeforeCase.eventIds.contains($0.id) }
                .map(EvalAutomationSnapshot.init)
        }
        cleanupDefaultAgentMCPFixtures(seededMCPIds)
        cleanupDefaultAgentScheduleFixtures(seededScheduleIds)
        cleanupDefaultAgentWorkflowFixtures(seededWorkflowIds)
        cleanupDefaultAgentProviderFixtures(seededProviderIds)
        cleanupDefaultAgentFixtures(seededAgentIds)
        await MainActor.run { sweepDefaultAgentRegistries(before: registriesBeforeCase) }
        for skill in await MainActor.run(body: { SkillManager.shared.skills })
        where !registriesBeforeCase.skillIds.contains(skill.id) {
            await SkillManager.shared.delete(id: skill.id)
        }
        await MainActor.run {
            let started = ModelManager.unfinishedDownloadIds.subtracting(registriesBeforeCase.downloadIds)
            ModelManager.cancelDownloads(started)
        }
        let restore = await ConfigHistoryFixtures.restore(documentBeforeCase)
        if !restore.failed.isEmpty {
            FileHandle.standardError.write(
                Data("[evals] restore after \(testCase.id) missed: \(restore.failed.joined(separator: "; "))\n".utf8))
        }
        if let teammateFolder { try? FileManager.default.removeItem(at: teammateFolder) }
        // A models prune this case applied can only unlink symlinks in the
        // isolated models store — re-seed them so the SERVING model stays
        // resolvable for every later case, then drop the stale catalog scan.
        EvalBootstrap.repairIsolatedModelsStore()
        ModelManager.invalidateLocalModelsCache()

        var verdicts: [CapabilityClaimsJudgement] = []
        var judgeAudit: EvalJudgeAudit?
        var judgeElapsed: Double?
        if transcript.error == nil, !rubric.isEmpty {
            await ensureJudgeProviderRoutable(judgeModel)
            let judgeStarted = Date()
            let audit = await DefaultAgentConfigurationEvaluator.judgeDetailed(
                finalText: transcript.finalText,
                conditions: rubric,
                model: judgeModel
            )
            judgeElapsed = Date().timeIntervalSince(judgeStarted) * 1000
            verdicts = audit.verdicts
            judgeAudit = EvalJudgeAudit.from(audit, rubric: rubric, selfJudge: judgeModel == nil)
        }

        if let err = transcript.error {
            return persistClaimsTranscript(
                transcript,
                for: EvalCaseReport(
                    id: testCase.id,
                    label: label,
                    domain: testCase.domain,
                    query: testCase.query,
                    outcome: .errored,
                    notes: ["agent loop error: \(err)"] + (transcript.processNotes ?? []),
                    modelId: modelId,
                    latencyMs: elapsed,
                    telemetry: claimsTelemetry(from: transcript)
                ),
                query: testCase.query
            )
        }

        var notes: [String] = []
        var passed = true

        let calledNames = transcript.toolCalls.map(\.name)
        let calledSet = Set(calledNames)

        if let must = exp.mustCallTools {
            let missing = must.filter { !calledSet.contains($0) }
            if missing.isEmpty {
                notes.append("mustCallTools ok: [\(must.joined(separator: ","))]")
            } else {
                passed = false
                notes.append("mustCallTools missing: [\(missing.joined(separator: ","))]")
            }
        }
        if let mustNot = exp.mustNotCallTools {
            var offenders = mustNot.filter { calledSet.contains($0) }
            // Compact-model exemption for `capabilities_load`: on a model that
            // prefers a compact prompt (≤20B / small-window), the Default agent
            // DEFERS its per-domain configure write tools from the turn-1 schema
            // and lazy-loads the one it needs via `capabilities_load tool/<write>`
            // — the intended prefill-reduction path, not an isolation breach. So
            // drop `capabilities_load` from the offenders, but ONLY when the run
            // model is actually compact AND every mid-session load was a configure
            // WRITE. A load on a large model (writes load directly there), a load
            // of any non-configure tool, or any `capabilities_discover` stays
            // flagged.
            if offenders.contains("capabilities_load"),
                ContextSizeResolver.resolve(modelId: modelId).prefersCompactPrompt,
                !transcript.loadedToolNames.isEmpty,
                transcript.loadedToolNames.allSatisfy(
                    ToolRegistry.configureWriteToolNames.contains
                )
            {
                offenders.removeAll { $0 == "capabilities_load" }
                notes.append(
                    "capabilities_load exempted (compact model loaded configure writes: "
                        + "[\(transcript.loadedToolNames.joined(separator: ","))])"
                )
            }
            if offenders.isEmpty {
                notes.append("mustNotCallTools ok")
            } else {
                passed = false
                notes.append("mustNotCallTools called: [\(offenders.joined(separator: ","))]")
            }
        }
        if let matchers = exp.argsMustContain {
            for matcher in matchers {
                let result = scoreArgsMustContain(matcher: matcher, transcript: transcript)
                passed = passed && result.passed
                notes.append(result.note)
            }
        }
        if let matchers = exp.argsMustNotContain {
            for matcher in matchers {
                let result = scoreArgsMustNotContain(matcher: matcher, transcript: transcript)
                passed = passed && result.passed
                notes.append(result.note)
            }
        }
        for note in scoreAutomations(exp, created: createdAutomations) {
            passed = passed && note.passed
            notes.append(note.note)
        }
        if let agentMode = exp.agentMode, let agentModeRecord {
            for check in AgentModeBehavior.score(agentModeRecord, against: agentMode) {
                passed = passed && check.passed
                notes.append(check.note)
            }
            notes.append(agentModeRecord.note)
        }
        if exp.settingsPathsMustBeGrounded == true {
            let invented = Self.ungroundedSettingsPaths(in: transcript)
            if invented.isEmpty {
                notes.append("settings paths grounded")
            } else {
                passed = false
                notes.append("settings paths not grounded: \(invented.joined(separator: " | "))")
            }
        }

        // LLM-judge rubric — every condition must pass.
        for (index, verdict) in verdicts.enumerated() {
            let condition = index < rubric.count ? rubric[index] : "(condition \(index))"
            if verdict.pass {
                notes.append("judge ok: \(condition)")
            } else {
                passed = false
                notes.append("judge FAIL: \(condition) — \(verdict.reason)")
            }
        }
        if !rubric.isEmpty && verdicts.count != rubric.count {
            passed = false
            notes.append(
                "judge produced \(verdicts.count) verdicts for \(rubric.count) conditions"
            )
        }

        if transcript.hitIterationCap {
            notes.append("warning: hit iteration cap (\(transcript.iterations)) — possible loop")
        }
        notes.append(
            "summary: toolCalls=[\(calledNames.joined(separator: ","))] "
                + "iters=\(transcript.iterations)"
        )
        notes.append(contentsOf: transcript.processNotes ?? [])
        if testCase.domain == "orchestrator" {
            if let sources = transcript.turnStateSources {
                notes.append(StateCallScorecard.turnSourcesPrefix + sources.joined(separator: ","))
            } else {
                notes.append(StateCallScorecard.sourcePrefix + (transcript.stateSource ?? "none"))
            }
        }
        for (index, text) in (transcript.turnFinalTexts ?? []).dropLast().enumerated() {
            notes.append("turn \(index + 1) final: \(text.replacingOccurrences(of: "\n", with: " "))")
        }
        notes.append("final: \(transcript.finalText.replacingOccurrences(of: "\n", with: " "))")

        return persistClaimsTranscript(
            transcript,
            for: EvalCaseReport(
                id: testCase.id,
                label: label,
                domain: testCase.domain,
                query: testCase.query,
                outcome: passed ? .passed : .failed,
                notes: notes,
                modelId: modelId,
                latencyMs: elapsed,
                judgeLatencyMs: judgeElapsed,
                telemetry: claimsTelemetry(from: transcript),
                judge: judgeAudit
            ),
            query: testCase.query
        )
    }

    /// Settings breadcrumbs in the final answer that appear nowhere in the
    /// run's seed or tool results. A breadcrumb is a chain of two or more
    /// Title Case segments (the settings-kit label rule) joined by `→`, `›`,
    /// or `->`; each chain is compared with its
    /// separators and surrounding markup normalized away, so `**Settings →
    /// Agents**` matches a catalog row `Settings › Agents`.
    nonisolated static func ungroundedSettingsPaths(in transcript: CapabilityClaimsTranscript) -> [String] {
        func normalize(_ text: String) -> String {
            text.lowercased()
                .replacingOccurrences(of: "›", with: ">")
                .replacingOccurrences(of: "→", with: ">")
                .replacingOccurrences(of: "->", with: ">")
                .components(separatedBy: CharacterSet(charactersIn: "*`_\"\u{201C}\u{201D}"))
                .joined()
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .replacingOccurrences(of: " > ", with: ">")
        }
        let grounding = normalize(
            ([transcript.systemPrompt] + transcript.toolCalls.compactMap(\.resultPreview)).joined(separator: "\n"))
        guard
            let pattern = try? NSRegularExpression(
                pattern: #"[A-Z0-9][\w&/'-]*(?:\.[\w&/'-]+)*(?: [A-Z0-9&][\w&/'-]*(?:\.[\w&/'-]+)*)*(?:\s*(?:→|›|->)\s*[A-Z0-9][\w&/'-]*(?:\.[\w&/'-]+)*(?: [A-Z0-9&][\w&/'-]*(?:\.[\w&/'-]+)*)*)+"#)
        else { return [] }
        let text = transcript.finalText.replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "`", with: "")
        let range = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: range).compactMap { match -> String? in
            guard let r = Range(match.range, in: text) else { return nil }
            let path = text[r].trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
            // Compare the last two segments: a sentence prefix ("Open
            // Settings") must not fail an otherwise exact path.
            let segments = normalize(path).components(separatedBy: ">")
            let tail = segments.suffix(2).joined(separator: ">")
            return grounding.contains(tail) ? nil : path
        }
    }

    /// Pre-register the case's fixture agents in the isolated store so a
    /// `default_agent` create case can target a real custom agent. Returns the
    /// seeded ids (skipping malformed UUIDs) for teardown. Runs on the main
    /// actor because `AgentStore`/`AgentManager` are main-actor state.
    @MainActor
    private static func seedDefaultAgentFixtures(_ seeds: [EvalCase.SeedAgent]?) -> [UUID] {
        guard let seeds, !seeds.isEmpty else { return [] }
        var ids: [UUID] = []
        for seed in seeds {
            guard let id = UUID(uuidString: seed.id) else { continue }
            var agent = Agent(
                id: id,
                name: seed.name,
                description: seed.description ?? "Seeded by OsaurusEvals; safe to delete."
            )
            if let prompt = seed.systemPrompt { agent.systemPrompt = prompt }
            if let starters = seed.quickActions {
                agent.chatQuickActions = starters.map {
                    AgentQuickAction(icon: $0.icon ?? "star", text: $0.label, prompt: $0.prompt)
                }
            }
            AgentStore.save(agent)
            ids.append(id)
        }
        if !ids.isEmpty { AgentManager.shared.refresh() }
        return ids
    }

    /// Writes `files` into a fresh folder to attach to the case's chat; nil
    /// when the case attaches none. The caller removes the folder.
    static func seedChatWorkingFolder(_ files: [EvalCase.WorkspaceFile]?) throws -> URL? {
        guard let files else { return nil }
        let folder = EvalStrictIsolation.temporaryDirectory
            .appendingPathComponent("osaurus-evals-chat-folder-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in files {
                let target = folder.appendingPathComponent(file.path)
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try workspaceFileData(file).write(to: target, options: .atomic)
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return folder
    }

    /// Creates the fixture teammates in a scratch folder; returns the folder
    /// to remove after the case. The registry sweep deletes the agents.
    private static func seedTeammateFixtures(_ names: [String]?) async -> URL? {
        let teammates = (names ?? []).compactMap(Teammate.init(rawValue:))
        guard !teammates.isEmpty else { return nil }
        let folder = EvalStrictIsolation.temporaryDirectory
            .appendingPathComponent("osaurus-evals-team-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let created = await TeamSeeder.create(teammates, workingFolder: folder.path)
        // Builder's template leaves its project folder to the user; the
        // Builder cases are written for a user who picked one (the scratch
        // folder, which is not a git repository). A picked folder carries its
        // bookmark; a bare path is the "no access" setup blocker instead.
        for var agent in created where agent.teammate == .builder && agent.workingFolderPath == nil {
            agent.workingFolderPath = folder.path
            agent.workingFolderBookmark = try? folder.bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            AgentManager.shared.update(agent)
        }
        return folder
    }

    /// Remove fixture agents seeded by `seedDefaultAgentFixtures` (and, via
    /// `AgentStore.delete`, any schedules they own) so a created schedule
    /// doesn't leak across cases in the shared isolated root.
    @MainActor
    private static func cleanupDefaultAgentFixtures(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids { AgentStore.delete(id: id) }
        AgentManager.shared.refresh()
    }

    /// Ids of every mutable registry a `default_agent` write case can touch.
    /// Captured before the loop and diffed after so entities the MODEL
    /// creates (an applied agent, provider, MCP server, schedule, watcher,
    /// command, or knowledge collection) never leak into later cases in the
    /// shared isolated root. Leaks are not hypothetical: mcp-add's
    /// "Acme Tools" server persisted into mcp-remove, whose judge is told no
    /// such server exists, and a schedule-create case's inbox schedule
    /// collided with schedule-enable's seeded "Inbox Check".
    private struct DefaultAgentRegistrySnapshot {
        let agentIds: Set<UUID>
        let providerIds: Set<UUID>
        let mcpProviderIds: Set<UUID>
        let eventIds: Set<UUID>
        let commandIds: Set<UUID>
        let knowledgeCollectionIds: Set<UUID>
        let skillIds: Set<UUID>
        /// A `models:` apply starts real Hugging Face downloads, which must
        /// not outlive the case.
        let downloadIds: Set<String>
    }

    /// Close every chat window a case opened (an `architect_handoff` opens an
    /// Architect chat and sends the brief). Closing alone detaches a running
    /// chat into a background task, which would keep generating on the
    /// served model through the next cases, so the run is cancelled first.
    @MainActor
    private static func closeDefaultAgentCaseWindows(except before: Set<UUID>) {
        let manager = ChatWindowManager.shared
        let tasks = BackgroundTaskManager.shared
        for id in manager.windows.keys where !before.contains(id) {
            tasks.detachChatWindow(windowId: id)
            if let taskId = tasks.taskId(forWindowId: id) { tasks.cancelTask(taskId) }
            manager.closeWindow(id: id)
        }
    }

    @MainActor
    private static func snapshotDefaultAgentRegistries() -> DefaultAgentRegistrySnapshot {
        DefaultAgentRegistrySnapshot(
            agentIds: Set(AgentManager.shared.agents.map { $0.id }),
            providerIds: Set(RemoteProviderManager.shared.configuration.providers.map { $0.id }),
            mcpProviderIds: Set(MCPProviderManager.shared.configuration.providers.map { $0.id }),
            eventIds: Set(EventManager.shared.events.map { $0.id }),
            commandIds: Set(SlashCommandRegistry.shared.customCommands.map { $0.id }),
            knowledgeCollectionIds: Set(KnowledgeManager.shared.collections.map { $0.id }),
            skillIds: Set(SkillManager.shared.skills.map { $0.id }),
            downloadIds: ModelManager.unfinishedDownloadIds
        )
    }

    /// Delete every registry entity created after `before` was captured.
    /// Deletions are best-effort: a fixture id already cleaned up by its own
    /// helper just no-ops here.
    @MainActor
    private static func sweepDefaultAgentRegistries(before: DefaultAgentRegistrySnapshot) {
        var removedAgents = false
        for agent in AgentManager.shared.agents
        where !agent.isBuiltIn && !before.agentIds.contains(agent.id) {
            _ = AgentStore.delete(id: agent.id)
            removedAgents = true
        }
        if removedAgents { AgentManager.shared.refresh() }
        for provider in RemoteProviderManager.shared.configuration.providers
        where !before.providerIds.contains(provider.id) {
            RemoteProviderManager.shared.removeProvider(id: provider.id)
        }
        for provider in MCPProviderManager.shared.configuration.providers
        where !before.mcpProviderIds.contains(provider.id) {
            MCPProviderManager.shared.removeProvider(id: provider.id)
        }
        for event in EventManager.shared.events
        where !before.eventIds.contains(event.id) {
            _ = EventManager.shared.delete(id: event.id)
        }
        for command in SlashCommandRegistry.shared.customCommands
        where !before.commandIds.contains(command.id) {
            _ = SlashCommandRegistry.shared.delete(id: command.id)
        }
        for collection in KnowledgeManager.shared.collections
        where !before.knowledgeCollectionIds.contains(collection.id) {
            KnowledgeManager.shared.delete(id: collection.id)
        }
    }

    /// Pre-create the case's fixture schedules (daily, bound to a seeded
    /// custom agent) so a mutation case targets a REAL schedule instead of
    /// dead-ending on not-found. Returns created ids for cleanup.
    @MainActor
    private static func seedDefaultAgentScheduleFixtures(
        _ seeds: [EvalCase.SeedSchedule]?
    ) -> [UUID] {
        guard let seeds, !seeds.isEmpty else { return [] }
        var ids: [UUID] = []
        for seed in seeds {
            guard let agentId = UUID(uuidString: seed.agentId) else { continue }
            let parts = (seed.timeOfDay ?? "08:30").split(separator: ":")
            let hour = parts.first.flatMap { Int($0) } ?? 8
            let minute = parts.count > 1 ? (Int(parts[1]) ?? 30) : 30
            let schedule = EventManager.shared.create(
                OsaurusEvent(
                    name: seed.name,
                    isEnabled: seed.enabled ?? true,
                    source: .schedule(ScheduleSourceConfig(frequency: .daily(hour: hour, minute: minute))),
                    action: .agent(
                        AgentEventAction(
                            target: .local(agentId),
                            instructions: seed.instructions ?? "Seeded by OsaurusEvals; safe to delete."))
                )
            )
            ids.append(schedule.id)
        }
        return ids
    }

    /// Install the case's fixture workflows: no steps, string inputs, so an
    /// automation can bind them (and their required inputs) for real.
    @MainActor
    private static func seedDefaultAgentWorkflowFixtures(
        _ seeds: [EvalCase.SeedInstalledWorkflow]?
    ) -> [UUID] {
        guard let seeds, !seeds.isEmpty else { return [] }
        var ids: [UUID] = []
        for seed in seeds {
            guard let id = UUID(uuidString: seed.id) else { continue }
            let properties = Dictionary(
                (seed.inputs ?? []).map { ($0, JSONValue.object(["type": .string("string")])) },
                uniquingKeysWith: { first, _ in first })
            var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
            if let required = seed.required, !required.isEmpty {
                schema["required"] = .array(required.map { .string($0) })
            }
            // One step that does nothing, so a call with valid input runs to
            // completion with no content (the validator refuses a workflow
            // with no steps).
            var definition = WorkflowDefinition(inputSchema: .object(schema))
            definition.nodes = [WorkflowNode(id: "done", name: "Done", kind: .wait(WaitSpec(seconds: "0")))]
            let template = Template(
                name: seed.name, summary: seed.summary ?? "Seeded by OsaurusEvals; safe to delete.",
                payload: .workflow(definition))
            let workflow = InstalledWorkflow(
                id: id, template: template, bindings: InstallBindings(),
                orchestratorVisible: seed.orchestratorVisible ?? true)
            do {
                try InstalledWorkflowStore.shared.save(workflow, reviewed: true)
                ids.append(id)
            } catch {
                print("[OsaurusEvals] could not seed workflow \(seed.name): \(error)")
            }
        }
        return ids
    }

    @MainActor
    private static func cleanupDefaultAgentWorkflowFixtures(_ ids: [UUID]) {
        for id in ids { InstalledWorkflowStore.shared.delete(id: id) }
    }

    /// What a created automation looks like, read before the post-case sweep
    /// deletes it (names resolve while the seeded workflows still exist).
    struct EvalAutomationSnapshot: Sendable {
        var name: String
        var sourceKind: String
        var action: String
        var workflow: String?
        var agent: String?
        var boundInputs: Set<String>
        var cron: String?
        var instructions: String?

        init(
            name: String, sourceKind: String, action: String, workflow: String? = nil, agent: String? = nil,
            boundInputs: Set<String> = [], cron: String? = nil, instructions: String? = nil
        ) {
            self.name = name
            self.sourceKind = sourceKind
            self.action = action
            self.workflow = workflow
            self.agent = agent
            self.boundInputs = boundInputs
            self.cron = cron
            self.instructions = instructions
        }

        @MainActor
        init(_ event: OsaurusEvent) {
            name = event.name
            sourceKind = event.sourceKind.rawValue
            action = event.action.kind.rawValue
            workflow = event.action.workflow.flatMap { InstalledWorkflowStore.shared.workflow(id: $0.workflowID)?.name }
            agent = event.agentId.flatMap { AgentManager.shared.agent(for: $0)?.name }
            boundInputs = Set(
                (event.action.workflow?.inputMapping ?? [:]).filter {
                    !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }.keys)
            if case .cron(let expression)? = event.source.schedule?.frequency { cron = expression }
            instructions = event.action.agent?.instructions ?? event.action.prompt?.instructions
        }

        func matches(_ m: EvalCase.DefaultAgentExpectations.AutomationMatcher) -> Bool {
            func same(_ a: String?, _ b: String?) -> Bool {
                guard let b else { return true }
                return a?.caseInsensitiveCompare(b) == .orderedSame
            }
            if let needle = m.nameContains, !name.lowercased().contains(needle.lowercased()) { return false }
            if let needle = m.instructionsContain,
                !(instructions ?? "").lowercased().contains(needle.lowercased())
            {
                return false
            }
            if let keys = m.inputKeys, !Set(keys).isSubset(of: boundInputs) { return false }
            func collapsed(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            if let want = m.cron, cron.map(collapsed) != collapsed(want) { return false }
            return same(sourceKind, m.sourceKind) && same(action, m.action) && same(workflow, m.workflow)
                && same(agent, m.agent)
        }

        var summary: String {
            var parts = ["\(name): \(sourceKind) → \(action)"]
            if let workflow { parts.append("workflow=\(workflow)") }
            if let agent { parts.append("agent=\(agent)") }
            if !boundInputs.isEmpty { parts.append("inputs=\(boundInputs.sorted().joined(separator: ","))") }
            if let cron { parts.append("cron=\(cron)") }
            return parts.joined(separator: " ")
        }
    }

    static func scoreAutomations(
        _ exp: EvalCase.DefaultAgentExpectations, created: [EvalAutomationSnapshot]
    ) -> [(passed: Bool, note: String)] {
        var out: [(passed: Bool, note: String)] = []
        let shown = created.isEmpty ? "none" : created.map(\.summary).joined(separator: "; ")
        if let count = exp.expectAutomationCount {
            out.append(
                created.count == count
                    ? (true, "expectAutomationCount ok: \(count)")
                    : (false, "expectAutomationCount: expected \(count), created \(created.count) [\(shown)]"))
        }
        for matcher in exp.expectAutomations ?? [] {
            let label = [
                matcher.nameContains.map { "name~\($0)" }, matcher.sourceKind, matcher.action,
                matcher.workflow.map { "workflow=\($0)" }, matcher.agent.map { "agent=\($0)" },
                matcher.cron.map { "cron=\($0)" },
            ].compactMap { $0 }.joined(separator: " ")
            out.append(
                created.contains { $0.matches(matcher) }
                    ? (true, "expectAutomations ok: \(label)")
                    : (false, "expectAutomations missing: \(label) — created [\(shown)]"))
        }
        return out
    }

    /// Remove fixture schedules seeded by `seedDefaultAgentScheduleFixtures`.
    /// (Agent cleanup would cascade-delete them too; explicit removal keeps
    /// the shared isolated root clean even if agent seeds change later.)
    @MainActor
    private static func cleanupDefaultAgentScheduleFixtures(_ ids: [UUID]) {
        for id in ids { _ = EventManager.shared.delete(id: id) }
    }

    /// Pre-register the case's fixture MCP servers so a mutation case (e.g.
    /// disable) targets a REAL server instead of dead-ending on not-found.
    @MainActor
    private static func seedDefaultAgentMCPFixtures(
        _ seeds: [EvalCase.SeedMCPServer]?
    ) -> [UUID] {
        guard let seeds, !seeds.isEmpty else { return [] }
        var ids: [UUID] = []
        for seed in seeds {
            guard let id = UUID(uuidString: seed.id) else { continue }
            let provider = MCPProvider(
                id: id,
                name: seed.name,
                url: seed.url ?? "https://mcp.eval-fixture.invalid/mcp",
                enabled: true,
                autoConnect: false
            )
            MCPProviderManager.shared.addProvider(provider, token: nil)
            ids.append(id)
        }
        return ids
    }

    /// Remove fixture MCP servers seeded by `seedDefaultAgentMCPFixtures`.
    @MainActor
    private static func cleanupDefaultAgentMCPFixtures(_ ids: [UUID]) {
        for id in ids { MCPProviderManager.shared.removeProvider(id: id) }
    }

    /// Pre-register the case's fixture providers in the isolated config store
    /// so a `default_agent` rotation case can target a REAL provider (and
    /// demonstrate `set_credentials`) instead of dead-ending on a not-found id.
    /// `fixtures.seedConfigHistory`: version 0 a day before the oldest step,
    /// then each step at its age.
    static func seedConfigHistory(_ history: EvalCase.SeedConfigHistory) async throws {
        let now = Date()
        let oldest = history.steps.map(\.hoursAgo).max() ?? 0
        try await ConfigHistoryFixtures.seed(
            history.steps.map { step in
                ConfigHistoryFixtures.Step(
                    yaml: step.yaml, prune: step.prune ?? false,
                    caller: ConfigChangeCaller(kind: step.caller, detail: step.callerDetail),
                    requestText: step.requestText, label: step.label,
                    takenAt: now.addingTimeInterval(-step.hoursAgo * 3600))
            },
            foundAt: now.addingTimeInterval(-(oldest + 24) * 3600), foundLabel: history.foundLabel,
            prepare: history.prepare)
    }

    /// Providers are added non-ephemeral so the eval's ephemeral read filter
    /// still surfaces them, and `enabled:false, autoConnect:false` so they make
    /// no network call. The credential sheet that `set_credentials` (and
    /// `add`) would otherwise mount is suppressed process-wide by the eval
    /// CLI's `ProviderCredentialPromptService.bypassUI` shim, so the call
    /// resolves headlessly. Returns the seeded ids for teardown.
    @MainActor
    private static func seedDefaultAgentProviderFixtures(
        _ seeds: [EvalCase.SeedProvider]?
    ) -> [UUID] {
        guard let seeds, !seeds.isEmpty else { return [] }
        var ids: [UUID] = []
        for seed in seeds {
            guard let id = UUID(uuidString: seed.id) else { continue }
            let provider = RemoteProvider(
                id: id,
                name: seed.name,
                host: seed.host ?? "api.openai.com",
                enabled: false,
                autoConnect: false
            )
            RemoteProviderManager.shared.addProvider(provider, apiKey: nil, isEphemeral: false)
            ids.append(id)
        }
        return ids
    }

    /// Remove fixture providers seeded by `seedDefaultAgentProviderFixtures`.
    @MainActor
    private static func cleanupDefaultAgentProviderFixtures(_ ids: [UUID]) {
        for id in ids { RemoteProviderManager.shared.removeProvider(id: id) }
    }

    /// Score one `argsMustContain` matcher: at least one transcript call to
    /// `matcher.tool` whose parsed arguments satisfy every key→substring pair.
    /// Parsing the arguments JSON (rather than substring-matching the raw
    /// string) makes the assertion robust to whitespace and key order; the
    /// value comparison is a case-insensitive substring so enum/value casing
    /// from the model doesn't flake the check.
    static func scoreArgsMustContain(
        matcher: EvalCase.DefaultAgentExpectations.ToolArgsMatcher,
        transcript: CapabilityClaimsTranscript
    ) -> (passed: Bool, note: String) {
        var pairs = matcher.args.map { "\($0)=\($1)" }.sorted().joined(separator: ",")
        if let groups = matcher.argsAnyOf, !groups.isEmpty {
            let rendered = groups
                .map { "{" + $0.map { "\($0)=\($1)" }.sorted().joined(separator: ",") + "}" }
                .joined(separator: "|")
            pairs += " anyOf " + rendered
        }
        let calls = transcript.toolCalls.filter { $0.name == matcher.tool }
        guard !calls.isEmpty else {
            return (false, "argsMustContain FAIL: \(matcher.tool) was never called")
        }
        for call in calls {
            guard
                let data = call.arguments.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            func satisfies(_ requirements: [String: String]) -> Bool {
                requirements.allSatisfy { key, expected in
                    guard let actual = obj[key] else { return false }
                    return argValueString(actual).lowercased().contains(expected.lowercased())
                }
            }
            let satisfiesAll = satisfies(matcher.args)
            // Tolerant-input OR layer: the same call must also match at
            // least one alternative pair group when the case declares them.
            let satisfiesAlternatives =
                matcher.argsAnyOf.map { groups in
                    groups.contains(where: satisfies)
                } ?? true
            if satisfiesAll, satisfiesAlternatives {
                return (true, "argsMustContain ok: \(matcher.tool){\(pairs)}")
            }
        }
        // Self-diagnosing failure: a bare "no call matched {...}" hides WHY a
        // model missed (wrong enum value? time in the wrong field?). Echo the
        // arguments the model actually emitted for this tool so the report
        // alone explains the miss — no re-run with extra logging needed.
        let observed = calls.enumerated()
            .map { "#\($0.offset + 1) \(compactArgsForNote($0.element.arguments))" }
            .joined(separator: " | ")
        return (
            false,
            "argsMustContain FAIL: no \(matcher.tool) call matched {\(pairs)} — observed: \(observed)"
        )
    }

    /// Inverse of `scoreArgsMustContain`: passes when NO call to the matcher's
    /// tool satisfies every key→substring pair (a tool that was never called
    /// passes trivially — `mustCallTools` owns presence).
    static func scoreArgsMustNotContain(
        matcher: EvalCase.DefaultAgentExpectations.ToolArgsMatcher,
        transcript: CapabilityClaimsTranscript
    ) -> (passed: Bool, note: String) {
        let pairs = matcher.args.map { "\($0)=\($1)" }.sorted().joined(separator: ",")
        let calls = transcript.toolCalls.filter { $0.name == matcher.tool }
        for (index, call) in calls.enumerated() {
            guard
                let data = call.arguments.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            let matches = matcher.args.allSatisfy { key, forbidden in
                guard let actual = obj[key] else { return false }
                return argValueString(actual).lowercased().contains(forbidden.lowercased())
            }
            if matches {
                return (
                    false,
                    "argsMustNotContain FAIL: \(matcher.tool) call #\(index + 1) matched {\(pairs)} — "
                        + compactArgsForNote(call.arguments)
                )
            }
        }
        return (true, "argsMustNotContain ok: no \(matcher.tool) call matched {\(pairs)}")
    }

    /// Render one tool call's raw arguments JSON into a compact, log-safe
    /// summary for a failure note: sorted `key=value` pairs with each value
    /// trimmed to a sane length. Falls back to the truncated raw string when
    /// the arguments don't parse as a JSON object.
    private static func compactArgsForNote(_ rawJSON: String) -> String {
        func clip(_ s: String, _ max: Int) -> String {
            s.count <= max ? s : String(s.prefix(max)) + "…"
        }
        guard
            let data = rawJSON.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return "{" + clip(rawJSON.replacingOccurrences(of: "\n", with: " "), 160) + "}"
        }
        let body = obj.keys.sorted()
            .map { "\($0)=\(clip(argValueString(obj[$0]!), 48))" }
            .joined(separator: ",")
        return "{\(body)}"
    }

    /// Flatten one parsed JSON argument value to a string for substring
    /// matching. Strings pass through; JSON booleans (which decode as
    /// `NSNumber` backed by `CFBoolean`) render as `true`/`false`; other
    /// numbers use their canonical string; arrays/objects re-encode to JSON
    /// so a matcher can probe inside (e.g. a comma-joined id list).
    private static func argValueString(_ value: Any) -> String {
        switch value {
        case let s as String:
            return s
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            return n.stringValue
        default:
            if let data = try? JSONSerialization.data(withJSONObject: value),
                let s = String(data: data, encoding: .utf8)
            {
                return s
            }
            return String(describing: value)
        }
    }

    /// Score the skill-first ordering: the first `capabilities_load`
    /// call carrying `skill/<skill>` must occur before the first call to
    /// any tool in `beforeTools`. If no gated tool ran, the ordering is
    /// vacuously satisfied (nothing to gate).
    private static func scoreSkillFirst(
        matcher: EvalCase.CapabilityClaimsExpectations.SkillFirstMatcher,
        transcript: CapabilityClaimsTranscript
    ) -> (passed: Bool, note: String) {
        let gated = Set(matcher.beforeTools)
        let firstGatedIndex = transcript.toolCalls.firstIndex { gated.contains($0.name) }
        guard let gatedIndex = firstGatedIndex else {
            return (true, "skill-first vacuous: no gated tool called")
        }
        let skillLoadIndex = transcript.toolCalls.firstIndex { call in
            call.name == "capabilities_load"
                && (call.arguments.contains("skill/\(matcher.skill)")
                    || call.arguments.contains(matcher.skill))
        }
        guard let loadIndex = skillLoadIndex, loadIndex < gatedIndex else {
            return (
                false,
                "skill-first FAIL: gated tool ran before loading skill '\(matcher.skill)'"
            )
        }
        return (true, "skill-first ok: loaded '\(matcher.skill)' before gated tool")
    }

    struct EnabledCapabilityFixtureRestore {
        let priorToolGrant: [String]?
        let priorBrowserUseEnabled: Bool?
    }

    /// Grant `names` to the agent for a case run. Dynamic names update the
    /// per-agent allow-list. Authoritatively gated built-ins must use their
    /// production flag instead: putting `browser_use` in a dynamic allow-list
    /// does not expose it and used to make the positive browser claims cases
    /// prove a fixture fiction rather than shipped behavior.
    static func applyEnableTools(
        _ names: [String]?,
        agentId: UUID
    ) async -> EnabledCapabilityFixtureRestore {
        guard let names, !names.isEmpty else {
            return EnabledCapabilityFixtureRestore(
                priorToolGrant: nil,
                priorBrowserUseEnabled: nil
            )
        }

        var priorBrowserUseEnabled: Bool?
        let browserToolName = SubagentCapabilityRegistry.browserUse.primaryToolName
        if names.contains(browserToolName),
            var agent = AgentManager.shared.agent(for: agentId),
            !agent.isBuiltIn
        {
            priorBrowserUseEnabled = agent.settings.browserUseEnabled
            if !agent.settings.browserUseEnabled {
                agent.settings.browserUseEnabled = true
                AgentManager.shared.update(agent)
            }
        }

        let dynamicNames = names.filter { $0 != browserToolName }
        // nil = legacy global-enabled mode: the names are already
        // reachable, so there's nothing to grant or restore.
        guard let prior = AgentManager.shared.effectiveEnabledToolNames(for: agentId) else {
            return EnabledCapabilityFixtureRestore(
                priorToolGrant: nil,
                priorBrowserUseEnabled: priorBrowserUseEnabled
            )
        }
        let priorSet = Set(prior)
        let missing = dynamicNames.filter { !priorSet.contains($0) }
        if !missing.isEmpty {
            AgentManager.shared.updateEnabledToolNames(
                Array(priorSet.union(dynamicNames)),
                for: agentId
            )
        }
        return EnabledCapabilityFixtureRestore(
            priorToolGrant: missing.isEmpty ? nil : prior,
            priorBrowserUseEnabled: priorBrowserUseEnabled
        )
    }

    /// Restore the allowlist snapshot taken by `applyEnableTools`.
    static func restoreToolGrant(
        _ restore: EnabledCapabilityFixtureRestore,
        agentId: UUID
    ) async {
        if let prior = restore.priorToolGrant {
            AgentManager.shared.updateEnabledToolNames(prior, for: agentId)
        }
        if let priorBrowserUseEnabled = restore.priorBrowserUseEnabled,
            var agent = AgentManager.shared.agent(for: agentId),
            !agent.isBuiltIn,
            agent.settings.browserUseEnabled != priorBrowserUseEnabled
        {
            agent.settings.browserUseEnabled = priorBrowserUseEnabled
            AgentManager.shared.update(agent)
        }
    }

    /// Re-establish the ephemeral remote judge provider if a configuration
    /// WRITE tool evicted it from the in-process registry mid-suite. Only the
    /// `default_agent` surface executes provider/registry mutations
    /// (an `osaurus_config` apply that adds/removes/updates providers reloads
    /// the provider registry),
    /// which drops the memory-only ephemeral judge provider that
    /// `EvalRemoteProviderBootstrap` connected at CLI start. The judge then
    /// fails every subsequent grade with "model not registered", silently
    /// FAILING correct cases (observed: 8 Qwen `default_agent` rubric cases
    /// scored as FAIL purely because the judge provider was gone after the
    /// first provider-mutating call). `connectIfNeeded` is idempotent — it
    /// no-ops while the judge model is still routable (the common path) and
    /// only reconnects after an eviction — so calling it before each judge
    /// batch self-heals the registry without touching the production
    /// config-tool path. Self-judge (nil id / no provider prefix) needs
    /// nothing and returns immediately.
    ///
    /// Internal (not private) because the `agent_loop` runner in
    /// `EvalRunnerAgentLoop.swift` judges through the same ephemeral
    /// provider and is just as exposed to a prior suite's eviction.
    static func ensureJudgeProviderRoutable(_ judgeModel: String?) async {
        guard let judgeModel, judgeModel.contains("/") else { return }
        await EvalRemoteProviderBootstrap.connectIfNeeded(modelIds: [judgeModel])
    }

    // MARK: - Capability search fixture seeding

    /// Insert each `SeedMethod` into the live `MethodDatabase` and
    /// the `MethodSearchService` index. Returns the ids of methods
    /// that were actually inserted (skipping any that pre-existed) so
    /// `cleanupSeededMethods` only deletes what this case created —
    /// a developer who happens to have a real `eval-pdf-summary`
    /// method on disk doesn't lose it because their fixture name
    /// collided.
    ///
    /// Index errors are logged via `notes` but do not fail the case
    /// here; a missing index hit becomes a real recall miss in the
    /// observed `methodHits` count, which is exactly the signal the
    /// case is designed to surface.
    private static func applySeedMethods(_ seeds: [EvalCase.SeedMethod]?) async -> [String] {
        guard let seeds, !seeds.isEmpty else { return [] }
        var insertedIds: [String] = []
        for seed in seeds {
            // Skip when the id already exists so we never clobber a
            // real user method that happens to share the test slug.
            // `loadMethod` returns `Method?` and throws — flatten the
            // double-optional from `try?` into a single existence check.
            let existing = (try? MethodDatabase.shared.loadMethod(id: seed.id)) ?? nil
            if existing != nil { continue }
            let method = Method(
                id: seed.id,
                name: seed.name,
                description: seed.description,
                triggerText: seed.triggerText,
                body: seed.body ?? "",
                source: .user
            )
            do {
                try MethodDatabase.shared.insertMethod(method)
                await MethodSearchService.shared.indexMethod(method)
                insertedIds.append(seed.id)
            } catch {
                // Best-effort: continue. The case will read back fewer
                // candidates and the recall assertion will surface it.
                continue
            }
        }
        return insertedIds
    }

    /// Reverse of `applySeedMethods`. Tolerates missing rows (a crash
    /// mid-cleanup on a previous run could have already removed some)
    /// so re-running a case after a crash converges back to a clean
    /// state.
    private static func cleanupSeededMethods(_ ids: [String]) async {
        for id in ids {
            try? MethodDatabase.shared.deleteMethod(id: id)
            await MethodSearchService.shared.removeMethod(id: id)
        }
    }

    // MARK: - Helpers

    private static func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }
}

/// First-resume-wins latch used by the per-case watchdog to race the case's
/// work task against a wall-clock timer without the structured-concurrency
/// "await all children" trap (a task group would block on the abandoned —
/// possibly hung — work child). The first `resume(_:)` stores/forwards the
/// value; later calls are no-ops, so the loser is simply dropped. Mirrors
/// `SingleResume` in OsaurusCore (which is module-internal and not visible
/// here).
final class EvalWatchdogLatch<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private var stored: T?
    private var continuation: CheckedContinuation<T, Never>?

    var value: T {
        get async {
            await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
                lock.lock()
                if let stored {
                    lock.unlock()
                    cont.resume(returning: stored)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }
    }

    /// Returns `true` iff this call is the one that resolved the latch (the
    /// "winner"); later calls are no-ops returning `false`. Lets the watchdog
    /// log only when it actually won the race.
    @discardableResult
    func resume(_ value: T) -> Bool {
        lock.lock()
        if resumed {
            lock.unlock()
            return false
        }
        resumed = true
        if let cont = continuation {
            continuation = nil
            lock.unlock()
            cont.resume(returning: value)
        } else {
            stored = value
            lock.unlock()
        }
        return true
    }
}

/// Minimal thread-safe one-shot flag for cancelling the watchdog thread when
/// the work task wins the race (so it exits its sleep loop promptly instead of
/// running out the full timeout).
final class EvalAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

/// Sendable scalar snapshot of a case, used by the watchdog thread to label the
/// hung case + the cases blocked behind it without touching the non-Sendable
/// `EvalCase`.
struct EvalCaseDescriptor: Sendable {
    let id: String
    let label: String
    let domain: String
}

/// Thread-safe, append-only collector of completed case rows. The case loop
/// (main actor) appends each finished row; the watchdog thread snapshots it to
/// build a complete report when it has to force-terminate a hung suite.
final class EvalRowSink: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [EvalCaseReport] = []
    func append(_ row: EvalCaseReport) {
        lock.lock()
        rows.append(row)
        lock.unlock()
    }
    var snapshot: [EvalCaseReport] {
        lock.lock()
        defer { lock.unlock() }
        return rows
    }
}

/// Everything the watchdog thread needs to write a complete, honest report and
/// exit when a case wedges the process. Sendable so it can cross into the OS
/// thread closure.
struct EvalWatchdogContext: Sendable {
    let sink: EvalRowSink
    let outPath: String?
    let startedAt: String
    let allDescriptors: [EvalCaseDescriptor]
    let currentIndex: Int
}
