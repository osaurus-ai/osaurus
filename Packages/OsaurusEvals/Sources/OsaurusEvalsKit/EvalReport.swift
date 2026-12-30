//
//  EvalReport.swift
//  OsaurusEvalsKit
//
//  Result types emitted by `EvalRunner`. Codable so the CLI can dump
//  a machine-readable report (`--out report.json`) for downstream
//  baselining + scoreboard work; `formatHumanReadable` is what gets
//  printed to stdout for interactive runs.
//

import Foundation
import OsaurusCore

/// Outcome bucket for one case. `skipped` exists so a missing local
/// fixture (e.g. plugin not installed) reads as "didn't apply" rather
/// than "regressed" — an important distinction when sharing reports
/// across machines with different installs.
public enum EvalCaseOutcome: String, Sendable, Codable {
    case passed
    case failed
    case skipped
    case errored

    /// Fixed-width 4-char display tag — kept on the enum so any future
    /// surface (HTML report, CI annotation, etc.) gets the same labels.
    public var badge: String {
        switch self {
        case .passed: return "PASS"
        case .failed: return "FAIL"
        case .skipped: return "SKIP"
        case .errored: return "ERR "
        }
    }
}

/// Per-case generation + resource telemetry — the substrate the
/// optimization loop's speed/RAM workstream measures against. Every
/// field is optional so a row that didn't (or couldn't) sample a metric
/// reads as "no measurement" rather than a zeroed regression: remote
/// runs have no peak footprint, non-streaming steps have no decode tps,
/// and the very first case in a process has no meaningful KV delta.
public struct EvalCaseTelemetry: Sendable, Codable {
    /// Token-weighted mean decode speed (tokens/sec) across model steps.
    public let decodeTokensPerSecond: Double?
    /// First model step's prefill (prompt-processing) speed (tokens/sec).
    public let prefillTokensPerSecond: Double?
    /// Time-to-first-token for the first model step, milliseconds.
    public let ttftMs: Double?
    /// Wall-clock milliseconds until the model emits its first tool action.
    public let firstActionMs: Double?
    /// Total generated tokens across all model steps.
    public let completionTokens: Int?
    /// Estimated INPUT (prompt + tool-schema) tokens summed across every
    /// model step — the context-cost signal the optimization loop drives
    /// down. Computed deterministically at compose time via `TokenEstimator`
    /// (chars/4 + per-message overhead), so unlike the runtime-only
    /// decode/completion counters it is provider-independent and
    /// reproducible: a local MLX run and a remote frontier run on the same
    /// case are directly comparable. nil on rows that made no model call.
    public let promptTokensTotal: Int?
    /// Largest single-step input estimate — the context-window high-water
    /// mark (what has to fit the budget at the worst moment of the run).
    public let peakContextTokens: Int?
    /// Estimated total model tokens (`promptTokensTotal + completionTokens`).
    /// nil unless both were measured. The headline cost number; pair it with
    /// pass rate to read "same answers, fewer tokens".
    public let totalModelTokens: Int?
    /// Number of model steps (loop iterations that called the model).
    /// `promptTokensTotal / modelSteps` is the mean per-step context size.
    public let modelSteps: Int?
    /// How the agent loop ENDED (`AgentToolLoop.Exit`) — e.g. `finalResponse`,
    /// `iterationCapReached`, `toolRejected`. Present on every agent-loop row,
    /// including passing ones, so a report can group outcomes by termination
    /// instead of only by pass/fail.
    public let loopExit: String?
    /// WHICH branch produced `loopExit` (`AgentToolLoop.ExitOrigin`).
    /// `finalResponse` is returned from six distinct sites, three of them
    /// give-up paths after a bounded recovery was exhausted, so `loopExit`
    /// alone cannot separate an answer from a surrender.
    public let loopExitOrigin: String?
    /// Bounded-recovery attempts spent across the run. These are uncharged
    /// against the iteration budget and previously left no trace at all.
    public let loopRecoveryRetries: Int?
    /// Peak physical footprint (Activity-Monitor "Memory") sampled across
    /// the case, in megabytes — the value the AGENTS.md RAM gate reads.
    public let peakPhysFootprintMb: Double?
    /// Mean process CPU utilization (% of a single core; >100% when multiple
    /// cores are busy) across the case window. On Apple silicon MLX decode is
    /// GPU-bound, so this is HOST overhead — tokenizer, sampler, JSON, stream
    /// plumbing, harness orchestration — not the model's matmuls. A high
    /// value is an optimization target in its own right, not GPU compute.
    public let meanCpuPercent: Double?
    /// Peak instantaneous process CPU utilization (%) across the sampling
    /// ticks — the burst, vs the sustained `meanCpuPercent`.
    public let peakCpuPercent: Double?
    /// KV prefix-cache hits gained during this case (after − before from
    /// `ModelRuntime.batchDiagnosticsSnapshot`). A positive value on a
    /// multi-step agent_loop case is the prefix-reuse proof — for
    /// full-attention models. Stays 0 for hybrid SSM models (Qwen3), whose
    /// reuse shows up in the SSM-companion counters below; reading KV alone
    /// for a hybrid model would falsely report "no reuse".
    public let kvPrefixHitsDelta: Int?
    /// KV prefix-cache misses gained during this case — pairs with hits
    /// to show whether later iterations reused or re-prefilled.
    public let kvPrefixMissesDelta: Int?
    /// Paged-KV boundaries evicted during this case. A non-zero value is not
    /// itself a failure, but omitting it can make an apparent prefix-hit win
    /// hide cache churn on long or concurrent runs.
    public let pagedEvictionsDelta: Int?
    /// SSM-companion cache hits gained during this case — the cache-reuse
    /// signal for hybrid SSM models (Qwen-style), where a KV-prefix hit
    /// alone is not sufficient proof (per AGENTS.md cache-proof rules).
    public let ssmCompanionHitsDelta: Int?
    /// SSM-companion lookups that missed during this case.
    public let ssmCompanionMissesDelta: Int?
    /// SSM-companion re-derivations gained during this case. A re-derive
    /// is the SSM analog of a cold prefill; rising re-derives with flat
    /// hits means the companion cache isn't being reused.
    public let ssmCompanionReDerivesDelta: Int?
    /// Disk-L2 (block-disk) KV-cache hits gained during this case. The eval
    /// path exercises the `~/.osaurus/cache/kv_v2` lane, so this is a REAL
    /// runtime counter (not a paged-only concept): a hit proves a prefix was
    /// restored from the on-disk KV store rather than re-prefilled. Within a
    /// single run the in-memory cache usually serves a shared prefix first,
    /// so hits typically appear across runs (warm disk, cold memory).
    public let diskL2HitsDelta: Int?
    /// Disk-L2 KV-cache misses gained during this case (prefix not found on
    /// disk → had to prefill + store).
    public let diskL2MissesDelta: Int?
    /// Disk-L2 KV-cache stores gained during this case — proves the disk
    /// lane is actively persisting prefixes for later reuse.
    public let diskL2StoresDelta: Int?
    /// Disk-L2 boundaries removed by quota enforcement during this case.
    public let diskL2EvictionsDelta: Int?
    /// The `--mtp` control this run was executed under (`off`/`auto`/`dN`),
    /// echoed onto every agent-loop row so a report is self-describing.
    /// nil = no explicit control (process default resolution).
    public let mtpRequested: String?
    /// Load-time MTP launch status from the runtime's resolved plan —
    /// INDEPENDENT resolution evidence (not inferred from token stats).
    public let mtpLoadStatus: String?
    /// Per-request resolved draft strategy under current settings
    /// ("none" or "native_mtp:dN·…") captured while the model was
    /// resident — the second independent evidence layer.
    public let mtpRequestStrategy: String?
    /// Native-MTP evidence aggregated across the case's model steps, from
    /// the runtime's own per-generation stats (never inferred from
    /// settings). All nil = native MTP produced none of this case's tokens.
    /// `mtpDepth` is the max configured depth observed; `mtpActiveDepth`
    /// the min end-of-step depth (the most-downshifted step); the counters
    /// are sums. Drafted tokens = accepted + rejected.
    public let mtpDepth: Int?
    public let mtpActiveDepth: Int?
    public let mtpVerifyCalls: Int?
    public let mtpAcceptedDraftTokens: Int?
    public let mtpBonusTokens: Int?
    public let mtpRejectedTokens: Int?
    public let mtpARFallbackTokens: Int?
    /// Model steps whose tokens were produced by the native-MTP iterator.
    public let mtpStepsWithMTP: Int?
    /// One entry per model turn, for the agent-mode arms. nil on rows whose
    /// runner records no per-turn data.
    public let turns: [EvalTurnTelemetry]?

    public init(
        decodeTokensPerSecond: Double? = nil,
        prefillTokensPerSecond: Double? = nil,
        ttftMs: Double? = nil,
        firstActionMs: Double? = nil,
        completionTokens: Int? = nil,
        promptTokensTotal: Int? = nil,
        peakContextTokens: Int? = nil,
        totalModelTokens: Int? = nil,
        modelSteps: Int? = nil,
        loopExit: String? = nil,
        loopExitOrigin: String? = nil,
        loopRecoveryRetries: Int? = nil,
        peakPhysFootprintMb: Double? = nil,
        meanCpuPercent: Double? = nil,
        peakCpuPercent: Double? = nil,
        kvPrefixHitsDelta: Int? = nil,
        kvPrefixMissesDelta: Int? = nil,
        pagedEvictionsDelta: Int? = nil,
        ssmCompanionHitsDelta: Int? = nil,
        ssmCompanionMissesDelta: Int? = nil,
        ssmCompanionReDerivesDelta: Int? = nil,
        diskL2HitsDelta: Int? = nil,
        diskL2MissesDelta: Int? = nil,
        diskL2StoresDelta: Int? = nil,
        diskL2EvictionsDelta: Int? = nil,
        mtpRequested: String? = nil,
        mtpLoadStatus: String? = nil,
        mtpRequestStrategy: String? = nil,
        mtpDepth: Int? = nil,
        mtpActiveDepth: Int? = nil,
        mtpVerifyCalls: Int? = nil,
        mtpAcceptedDraftTokens: Int? = nil,
        mtpBonusTokens: Int? = nil,
        mtpRejectedTokens: Int? = nil,
        mtpARFallbackTokens: Int? = nil,
        mtpStepsWithMTP: Int? = nil,
        turns: [EvalTurnTelemetry]? = nil
    ) {
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.prefillTokensPerSecond = prefillTokensPerSecond
        self.ttftMs = ttftMs
        self.firstActionMs = firstActionMs
        self.completionTokens = completionTokens
        self.promptTokensTotal = promptTokensTotal
        self.peakContextTokens = peakContextTokens
        self.loopExit = loopExit
        self.loopExitOrigin = loopExitOrigin
        self.loopRecoveryRetries = loopRecoveryRetries
        self.totalModelTokens = totalModelTokens
        self.modelSteps = modelSteps
        self.peakPhysFootprintMb = peakPhysFootprintMb
        self.meanCpuPercent = meanCpuPercent
        self.peakCpuPercent = peakCpuPercent
        self.kvPrefixHitsDelta = kvPrefixHitsDelta
        self.kvPrefixMissesDelta = kvPrefixMissesDelta
        self.pagedEvictionsDelta = pagedEvictionsDelta
        self.ssmCompanionHitsDelta = ssmCompanionHitsDelta
        self.ssmCompanionMissesDelta = ssmCompanionMissesDelta
        self.ssmCompanionReDerivesDelta = ssmCompanionReDerivesDelta
        self.diskL2HitsDelta = diskL2HitsDelta
        self.diskL2MissesDelta = diskL2MissesDelta
        self.diskL2StoresDelta = diskL2StoresDelta
        self.diskL2EvictionsDelta = diskL2EvictionsDelta
        self.mtpRequested = mtpRequested
        self.mtpLoadStatus = mtpLoadStatus
        self.mtpRequestStrategy = mtpRequestStrategy
        self.mtpDepth = mtpDepth
        self.mtpActiveDepth = mtpActiveDepth
        self.mtpVerifyCalls = mtpVerifyCalls
        self.mtpAcceptedDraftTokens = mtpAcceptedDraftTokens
        self.mtpBonusTokens = mtpBonusTokens
        self.mtpRejectedTokens = mtpRejectedTokens
        self.mtpARFallbackTokens = mtpARFallbackTokens
        self.mtpStepsWithMTP = mtpStepsWithMTP
        self.turns = turns
    }

    /// True when no field carries a measurement — used to avoid emitting
    /// an all-null telemetry object on deterministic (no-model) rows.
    public var isEmpty: Bool {
        decodeTokensPerSecond == nil && prefillTokensPerSecond == nil
            && ttftMs == nil && firstActionMs == nil && completionTokens == nil
            && promptTokensTotal == nil && peakContextTokens == nil
            && loopExit == nil && loopExitOrigin == nil && loopRecoveryRetries == nil
            && totalModelTokens == nil && modelSteps == nil
            && peakPhysFootprintMb == nil && meanCpuPercent == nil
            && peakCpuPercent == nil && kvPrefixHitsDelta == nil
            && kvPrefixMissesDelta == nil && pagedEvictionsDelta == nil
            && ssmCompanionHitsDelta == nil && ssmCompanionMissesDelta == nil
            && ssmCompanionReDerivesDelta == nil && diskL2HitsDelta == nil
            && diskL2MissesDelta == nil && diskL2StoresDelta == nil
            && diskL2EvictionsDelta == nil
            && mtpRequested == nil && mtpLoadStatus == nil
            && mtpRequestStrategy == nil
            && mtpDepth == nil && mtpActiveDepth == nil
            && mtpVerifyCalls == nil && mtpAcceptedDraftTokens == nil
            && mtpBonusTokens == nil && mtpRejectedTokens == nil
            && mtpARFallbackTokens == nil && mtpStepsWithMTP == nil
            && turns == nil
    }
}

/// Persisted audit of the LLM-judge call that graded a case's rubric.
/// Rubric grades used to be write-only prose in `notes` (and only for
/// failures) — the structured record makes a disputed grade auditable
/// from the report alone: which judge graded, what it decided per
/// condition, and what it actually replied (`raw`). The JudgeCalibration
/// lane also reads these to score the judge itself.
public struct EvalJudgeAudit: Sendable, Codable {
    /// One graded rubric condition, index-aligned to the case's rubric.
    public struct Verdict: Sendable, Codable {
        public let condition: String
        public let pass: Bool
        public let reason: String

        public init(condition: String, pass: Bool, reason: String) {
            self.condition = condition
            self.pass = pass
            self.reason = reason
        }
    }

    /// The model that actually graded (post-resolution — the run model
    /// itself when self-judging).
    public let modelId: String
    /// True when the judge was the run model itself (weaker grade; the
    /// matrix comparability check flags columns built this way).
    public let selfJudge: Bool
    public let verdicts: [Verdict]
    /// Raw judge reply from the graded attempt (capped at `rawCap` chars
    /// so a chatty judge can't bloat reports). nil when every attempt
    /// threw before returning a body.
    public let raw: String?
    /// Retry-ladder attempts the judge call consumed (>1 ⇒ a thrown call
    /// was retried — the judge-stability signal).
    public let attempts: Int?

    public init(
        modelId: String,
        selfJudge: Bool,
        verdicts: [Verdict],
        raw: String?,
        attempts: Int? = nil
    ) {
        self.modelId = modelId
        self.selfJudge = selfJudge
        self.verdicts = verdicts
        self.raw = raw
        self.attempts = attempts
    }

    /// Cap on persisted raw judge output. Temperature-0 judge replies are
    /// short JSON (max_tokens 1024), so this only trims pathological prose.
    public static let rawCap = 4000

    /// Build the persisted audit from a core judge audit + the rubric it
    /// graded. `selfJudge` is the RESOLUTION fact (the runner knows whether
    /// it passed an explicit judge or fell back to the run model).
    public static func from(
        _ audit: CapabilityClaimsJudgeAudit,
        rubric: [String],
        selfJudge: Bool
    ) -> EvalJudgeAudit {
        let verdicts = audit.verdicts.enumerated().map { index, verdict in
            Verdict(
                condition: index < rubric.count ? rubric[index] : "(condition \(index))",
                pass: verdict.pass,
                reason: verdict.reason
            )
        }
        let cappedRaw = audit.raw.map { raw -> String in
            raw.count <= rawCap ? raw : String(raw.prefix(rawCap)) + "…[truncated]"
        }
        return EvalJudgeAudit(
            modelId: audit.judgeModelId,
            selfJudge: selfJudge,
            verdicts: verdicts,
            raw: cappedRaw,
            attempts: audit.attempts
        )
    }
}

/// Per-tool usage counters for one `agent_loop` case — the
/// tool-discipline scorecard. `calls` counts every processed call
/// (executed + dedupe replays), `errors` counts error envelopes,
/// `deduped` counts dedupe replays.
public struct ToolUsageStat: Sendable, Codable {
    public let tool: String
    public let calls: Int
    public let errors: Int
    public let deduped: Int

    public init(tool: String, calls: Int, errors: Int, deduped: Int) {
        self.tool = tool
        self.calls = calls
        self.errors = errors
        self.deduped = deduped
    }
}

/// Typed reason a row did not run. The message preserves provider/runtime
/// detail while `kind` gives matrix tooling a stable grouping key.
public struct EvalBlockerReason: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable {
        case vmnetContention
        case sandboxCooldown
        case sandboxUnavailable
        case missingDependency
        case unsupportedHarness
        case priorCaseTimeout
        case other
    }

    public let kind: Kind
    public let message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }

    public static func infer(from notes: [String]) -> EvalBlockerReason? {
        guard let message = notes.first else { return nil }
        let lower = message.lowercased()
        let kind: Kind
        if lower.contains("vmnet") || lower.contains("address already in use")
            || lower.contains("resource busy")
        {
            kind = .vmnetContention
        } else if lower.contains("cooldown") || lower.contains("cool-down") {
            kind = .sandboxCooldown
        } else if lower.contains("sandbox unavailable") || lower.contains("sandbox") {
            kind = .sandboxUnavailable
        } else if lower.contains("missing plugin") || lower.contains("not installed") {
            kind = .missingDependency
        } else if lower.contains("supports host-folder") || lower.contains("unsupported") {
            kind = .unsupportedHarness
        } else if lower.contains("blocked: not run") && lower.contains("prior case") {
            kind = .priorCaseTimeout
        } else {
            kind = .other
        }
        return EvalBlockerReason(kind: kind, message: message)
    }
}

/// Single-case row in the eval report.
public struct EvalCaseReport: Sendable, Codable {
    public struct TrialSummary: Sendable, Codable {
        public let outcome: EvalCaseOutcome
        public let notes: [String]
        public let latencyMs: Double?
        public let toolUsage: [ToolUsageStat]?
        public let telemetry: EvalCaseTelemetry?
        public let context: ContextAttribution?
        public let blocker: EvalBlockerReason?
        public let contextWindow: Int?
        public let maxOutputTokens: Int?
        /// Raw cache evidence for this specific repeat, including failed turns.
        public let cacheProof: CacheProofTranscript?

        public init(
            outcome: EvalCaseOutcome,
            notes: [String],
            latencyMs: Double?,
            toolUsage: [ToolUsageStat]?,
            telemetry: EvalCaseTelemetry?,
            context: ContextAttribution?,
            blocker: EvalBlockerReason? = nil,
            contextWindow: Int? = nil,
            maxOutputTokens: Int? = nil,
            cacheProof: CacheProofTranscript? = nil
        ) {
            self.outcome = outcome
            self.notes = notes
            self.latencyMs = latencyMs
            self.toolUsage = toolUsage
            self.telemetry = telemetry
            self.context = context
            self.blocker = blocker
            self.contextWindow = contextWindow
            self.maxOutputTokens = maxOutputTokens
            self.cacheProof = cacheProof
        }

        init(row: EvalCaseReport) {
            self.init(
                outcome: row.outcome,
                notes: row.notes,
                latencyMs: row.latencyMs,
                toolUsage: row.toolUsage,
                telemetry: row.telemetry,
                context: row.context,
                blocker: row.blocker,
                cacheProof: row.cacheProof
            )
        }
    }
    public let id: String
    public let label: String
    public let domain: String
    /// User-facing query that drove the case. Captured here (rather
    /// than re-derived from the source file) so a JSON report is fully
    /// self-describing — readers don't have to keep the suite around
    /// to interpret a result.
    public let query: String?
    public let outcome: EvalCaseOutcome
    /// Capability-search snapshot for `domain == "capability_search"`
    /// rows. Carries both raw and accepted hits so the
    /// `--report-forensics` CLI flag can compute the H1/H2/H3
    /// disambiguation block without re-running the eval.
    public let capabilitySearch: CapabilitySearchEvaluation?
    /// One-line per-component diagnostic — populated for `failed` and
    /// `errored` so a glance at the report tells you WHAT broke without
    /// rerunning. Empty for clean passes.
    public let notes: [String]
    public let modelId: String
    /// Wall-clock of the CASE WORK ONLY — the agent loop / distillation /
    /// script run — normalized across domains to EXCLUDE judge calls.
    /// (Historically capability_claims/default_agent folded judge time in
    /// while agent_loop didn't, so cross-domain latency wasn't comparable.)
    public let latencyMs: Double?
    /// Wall-clock of the LLM-judge call(s) that graded this row, reported
    /// separately so rubric-graded rows stay latency-comparable with
    /// deterministic ones. nil when nothing was judged.
    public let judgeLatencyMs: Double?
    /// Per-tool usage counters for `agent_loop` rows. nil for other
    /// domains. Aggregated suite-wide into the console summary so each
    /// model gets a tool-discipline scorecard, not just pass/fail.
    public let toolUsage: [ToolUsageStat]?
    /// Generation + resource telemetry (decode tok/s, TTFT, prefill
    /// tok/s, peak RAM, KV prefix-hit delta). nil for deterministic
    /// (no-model) rows; populated for model-driven domains. The
    /// optimization loop's speed/RAM scoreboard reads this.
    public let telemetry: EvalCaseTelemetry?
    /// Number of trials this row aggregates (`--repeat N`). nil for
    /// single-execution rows, so pre-repeat reports decode unchanged
    /// and a nil reads as "one execution, no repeat evidence".
    public let trials: Int?
    /// How many of `trials` passed. `0 < trialsPassed < trials` is the
    /// observed-flaky signal the diff/history tooling reads.
    public let trialsPassed: Int?
    /// Raw compact evidence for every repeat execution. Matrix metrics read
    /// these instead of a representative merged row.
    public let trialSummaries: [TrialSummary]?
    /// Typed skip/blocker reason for stable matrix grouping.
    public let blocker: EvalBlockerReason?
    /// Structured audit of the LLM-judge call that graded this case's
    /// rubric (judge model, per-condition verdicts, raw reply). nil for
    /// rows with no rubric or domains that don't judge.
    public let judge: EvalJudgeAudit?
    /// Per-contributor context attribution (system-prompt sections,
    /// per-tool schema tokens, memory, first/peak/cumulative step inputs,
    /// history composition). Populated for `agent_loop` and
    /// `prompt_surface` rows — on SUCCESSFUL cases too, so the
    /// optimization loop can read "where do the tokens go" without
    /// forcing a failure. nil for domains that don't compose.
    public let context: ContextAttribution?
    /// Exact cache-proof transcript retained on errors and successes. Optional
    /// so historical reports decode unchanged; counters on failed rows remain
    /// diagnostics, not a successful cache qualification.
    public let cacheProof: CacheProofTranscript?

    /// Pass fraction across trials — nil for single-execution rows.
    public var passRate: Double? {
        guard let trials, trials > 0, let trialsPassed else { return nil }
        return Double(trialsPassed) / Double(trials)
    }

    /// True when repeated trials disagreed (some passed, some didn't) —
    /// the per-case flakiness marker.
    public var isFlaky: Bool {
        guard let trials, let trialsPassed else { return false }
        return trialsPassed > 0 && trialsPassed < trials
    }

    public init(
        id: String,
        label: String,
        domain: String,
        query: String? = nil,
        outcome: EvalCaseOutcome,
        capabilitySearch: CapabilitySearchEvaluation? = nil,
        notes: [String],
        modelId: String,
        latencyMs: Double?,
        judgeLatencyMs: Double? = nil,
        toolUsage: [ToolUsageStat]? = nil,
        telemetry: EvalCaseTelemetry? = nil,
        trials: Int? = nil,
        trialsPassed: Int? = nil,
        trialSummaries: [TrialSummary]? = nil,
        blocker: EvalBlockerReason? = nil,
        judge: EvalJudgeAudit? = nil,
        context: ContextAttribution? = nil,
        cacheProof: CacheProofTranscript? = nil
    ) {
        self.id = id
        self.label = label
        self.domain = domain
        self.query = query
        self.outcome = outcome
        self.capabilitySearch = capabilitySearch
        self.notes = notes
        self.modelId = modelId
        self.latencyMs = latencyMs
        self.judgeLatencyMs = judgeLatencyMs
        self.toolUsage = toolUsage
        self.telemetry = (telemetry?.isEmpty ?? true) ? nil : telemetry
        self.trials = trials
        self.trialsPassed = trialsPassed
        self.trialSummaries = trialSummaries
        self.blocker = blocker
        self.judge = judge
        self.context = context
        self.cacheProof = cacheProof
    }

    /// Build an early-exit row (decode failure, unknown domain, missing
    /// fixture). The `notes` array is the only diagnostic because we
    /// never ran the case.
    public static func terminal(
        id: String,
        label: String,
        domain: String,
        outcome: EvalCaseOutcome,
        notes: [String],
        modelId: String
    ) -> EvalCaseReport {
        EvalCaseReport(
            id: id,
            label: label,
            domain: domain,
            query: nil,
            outcome: outcome,
            capabilitySearch: nil,
            notes: notes,
            modelId: modelId,
            latencyMs: nil,
            blocker: outcome == .skipped ? EvalBlockerReason.infer(from: notes) : nil
        )
    }

    /// Fold N per-trial rows of the SAME case (`--repeat N`) into one
    /// aggregate row. Aggregation rules:
    ///
    ///   - 1 trial → returned unchanged (no `trials` fields), so a default
    ///     run's report is byte-identical to the pre-repeat schema.
    ///   - All trials skipped → the first row unchanged (skip gates are
    ///     host-deterministic; repeating adds no signal).
    ///   - Outcome: `passed` on a STRICT majority of non-skipped trials
    ///     (ties are conservative fails); `errored` only when every
    ///     non-passed trial errored (harness trouble, not model flake).
    ///   - `latencyMs`: mean across trials that measured one — the fair
    ///     per-case cost estimate.
    ///   - Compatibility `notes` / `telemetry` / snapshots: taken from a
    ///     representative trial and prefixed with a trial summary. Every raw
    ///     compact trial is also retained in `trialSummaries`; matrix metrics
    ///     read those samples rather than the representative fields.
    /// `passThreshold` (case-declared, 0…1] — see `EvalCase.passThreshold`)
    /// replaces the default strict-majority rule: the merged row passes
    /// when `passed/scored ≥ passThreshold`. nil → strict majority.
    public static func mergedTrials(
        _ rows: [EvalCaseReport],
        passThreshold: Double? = nil
    ) -> EvalCaseReport {
        guard let first = rows.first else {
            preconditionFailure("mergedTrials requires at least one trial row")
        }
        guard rows.count > 1 else { return first }

        let scored = rows.filter { $0.outcome != .skipped }
        guard !scored.isEmpty else { return first }

        let passedCount = scored.filter { $0.outcome == .passed }.count
        let passes: Bool
        if let passThreshold {
            let clamped = min(1.0, max(0.0, passThreshold))
            passes = Double(passedCount) / Double(scored.count) >= clamped
        } else {
            passes = passedCount * 2 > scored.count
        }
        let outcome: EvalCaseOutcome
        if passes {
            outcome = .passed
        } else if scored.allSatisfy({ $0.outcome == .errored }) {
            outcome = .errored
        } else {
            outcome = .failed
        }

        let representative =
            rows.first { $0.outcome == outcome } ?? first
        let latencies = rows.compactMap(\.latencyMs)
        let meanLatency = latencies.isEmpty ? nil : latencies.reduce(0, +) / Double(latencies.count)
        let judgeLatencies = rows.compactMap(\.judgeLatencyMs)
        let meanJudgeLatency =
            judgeLatencies.isEmpty ? nil : judgeLatencies.reduce(0, +) / Double(judgeLatencies.count)

        var notes: [String] = []
        var summary = "trials: \(passedCount)/\(rows.count) passed"
        if passedCount > 0 && passedCount < rows.count { summary += " — FLAKY" }
        notes.append(summary)
        if passedCount != 0 && passedCount != rows.count {
            let perTrial = rows.enumerated()
                .map { "trial \($0.offset + 1): \($0.element.outcome.rawValue)" }
                .joined(separator: ", ")
            notes.append(perTrial)
        }
        notes.append(contentsOf: representative.notes)

        return EvalCaseReport(
            id: first.id,
            label: first.label,
            domain: first.domain,
            query: first.query,
            outcome: outcome,
            capabilitySearch: representative.capabilitySearch,
            notes: notes,
            modelId: first.modelId,
            latencyMs: meanLatency,
            judgeLatencyMs: meanJudgeLatency,
            toolUsage: representative.toolUsage,
            telemetry: representative.telemetry,
            trials: rows.count,
            trialsPassed: passedCount,
            trialSummaries: rows.map { TrialSummary(row: $0) },
            blocker: outcome == .skipped
                ? representative.blocker ?? EvalBlockerReason.infer(from: representative.notes)
                : nil,
            judge: representative.judge,
            context: representative.context,
            cacheProof: representative.cacheProof
        )
    }
}

/// Aggregated report for one runner invocation. Carries every case row
/// plus run-level metadata (which model, when, summary counts).
public struct EvalReport: Sendable, Codable {
    public let modelId: String
    /// ISO-8601 timestamp of when the runner started. Captured here so
    /// per-model scoreboards can stack reports without name collisions.
    public let startedAt: String
    public let cases: [EvalCaseReport]
    /// Run provenance (hardware, OS, Osaurus build, judge, catalog hash).
    /// nil on reports written before this block existed, and on internal
    /// constructions that don't attach it; the CLI's `run` path populates
    /// it so every emitted report JSON is self-describing — the substrate
    /// crowdsourced model-compatibility contributions are built from.
    public let environment: RunEnvironment?

    public var counts: Counts { Counts(cases: cases) }

    public init(
        modelId: String,
        startedAt: String,
        cases: [EvalCaseReport],
        environment: RunEnvironment? = nil
    ) {
        self.modelId = modelId
        self.startedAt = startedAt
        self.cases = cases
        self.environment = environment
    }

    /// Return a copy with `environment` attached — used by the CLI to stamp
    /// provenance onto the report the runner produced before it is printed
    /// and written to JSON.
    public func withEnvironment(_ environment: RunEnvironment) -> EvalReport {
        EvalReport(modelId: modelId, startedAt: startedAt, cases: cases, environment: environment)
    }

    public struct Counts: Sendable, Codable {
        public let total: Int
        public let passed: Int
        public let failed: Int
        public let skipped: Int
        public let errored: Int

        public init(cases: [EvalCaseReport]) {
            total = cases.count
            passed = cases.filter { $0.outcome == .passed }.count
            failed = cases.filter { $0.outcome == .failed }.count
            skipped = cases.filter { $0.outcome == .skipped }.count
            errored = cases.filter { $0.outcome == .errored }.count
        }
    }

    // MARK: - Output

    public func toJSON(prettyPrinted: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting =
            prettyPrinted
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Human-readable table — what the CLI prints to stdout. Compact
    /// enough to scan a 6-case run in a single terminal screen.
    /// `verbose` adds per-case diagnostics (the case query) — use it
    /// when chasing a specific failure.
    public func formatHumanReadable(verbose: Bool = false) -> String {
        var lines: [String] = []
        lines.append("Eval report")
        lines.append("  model:     \(modelId)")
        if let embeddingModel = environment?.embeddingModel {
            lines.append("  embedder:  \(embeddingModel)")
        }
        lines.append("  startedAt: \(startedAt)")
        let c = counts
        lines.append(
            "  totals:    \(c.total) total · \(c.passed) passed · \(c.failed) failed · "
                + "\(c.skipped) skipped · \(c.errored) errored"
        )
        lines.append("")
        for row in cases {
            let latencyStr = row.latencyMs.map { String(format: "%5.0fms", $0) } ?? "      —"
            // Judge time is deliberately OUTSIDE latencyMs (which measures
            // only the case's own work); surface it alongside so rubric
            // rows still show their full wall-clock story.
            let judgeStr = row.judgeLatencyMs.map { String(format: " +judge %.0fms", $0) } ?? ""
            let trialsStr: String
            if let trials = row.trials, let passed = row.trialsPassed {
                trialsStr = "  (\(passed)/\(trials)\(row.isFlaky ? " FLAKY" : ""))"
            } else {
                trialsStr = ""
            }
            lines.append("[\(row.outcome.badge)] \(row.id)  \(latencyStr)\(judgeStr)\(trialsStr)")
            for note in row.notes { lines.append("       · \(note)") }
            if let telemetryLine = Self.formatTelemetryLine(row.telemetry) {
                lines.append("       · \(telemetryLine)")
            }
            if let contextLine = Self.formatContextLine(row.context) {
                lines.append("       · \(contextLine)")
            }
            if verbose { appendVerboseDiagnostics(for: row, into: &lines) }
        }
        if let usageLines = formatAggregatedToolUsage() {
            lines.append("")
            lines.append(contentsOf: usageLines)
        }
        if let perfLines = formatAggregatedTelemetry() {
            lines.append("")
            lines.append(contentsOf: perfLines)
        }
        if let contextLines = formatAggregatedContext() {
            lines.append("")
            lines.append(contentsOf: contextLines)
        }
        if let stateCalls = StateCallScorecard(rows: cases) {
            lines.append("")
            lines.append(contentsOf: stateCalls.formatLines())
        }
        return lines.joined(separator: "\n")
    }

    /// Suite-wide context-attribution rollup: mean first-step cost plus
    /// the largest mean contributors (sections and tools) across every
    /// row that carried an attribution block. nil when no row did.
    private func formatAggregatedContext() -> [String]? {
        let attributed = cases.compactMap(\.context)
        guard !attributed.isEmpty else { return nil }
        var lines = ["[context attribution] (rows with compose evidence, suite-wide)"]
        let firstSteps = attributed.compactMap(\.firstStepInputTokens)
        if !firstSteps.isEmpty {
            lines.append(
                "  first-step tok  mean=\(firstSteps.reduce(0, +) / firstSteps.count)  "
                    + "min=\(firstSteps.min() ?? 0)  max=\(firstSteps.max() ?? 0)  (n=\(firstSteps.count))"
            )
        }
        var totals: [String: Int] = [:]
        var counts: [String: Int] = [:]
        for a in attributed {
            for s in a.sections {
                totals["§\(s.id)", default: 0] += s.tokens
                counts["§\(s.id)", default: 0] += 1
            }
            for t in a.tools {
                totals["tool:\(t.name)", default: 0] += t.tokens
                counts["tool:\(t.name)", default: 0] += 1
            }
        }
        let ranked = totals
            .map { (name: $0.key, mean: $0.value / max(1, counts[$0.key] ?? 1)) }
            .sorted { $0.mean > $1.mean }
            .prefix(10)
        for entry in ranked {
            let nameCol = entry.name.padding(
                toLength: max(28, entry.name.count), withPad: " ", startingAt: 0)
            lines.append("  \(nameCol) mean≈\(entry.mean) tok  (n=\(counts[entry.name] ?? 0))")
        }
        return lines
    }

    /// Suite-wide tool-usage table aggregated across every `agent_loop`
    /// row that carried per-tool counters. nil when no row did (non-loop
    /// suites print nothing extra).
    private func formatAggregatedToolUsage() -> [String]? {
        var calls: [String: Int] = [:]
        var errors: [String: Int] = [:]
        var deduped: [String: Int] = [:]
        for row in cases {
            for stat in row.toolUsage ?? [] {
                calls[stat.tool, default: 0] += stat.calls
                errors[stat.tool, default: 0] += stat.errors
                deduped[stat.tool, default: 0] += stat.deduped
            }
        }
        guard !calls.isEmpty else { return nil }
        var lines = ["[tool usage] (agent_loop rows, suite-wide)"]
        for tool in calls.keys.sorted() {
            let total = calls[tool] ?? 0
            let err = errors[tool] ?? 0
            let dd = deduped[tool] ?? 0
            let toolCol = tool.padding(toLength: max(22, tool.count), withPad: " ", startingAt: 0)
            lines.append(
                "  \(toolCol) calls=\(total)  errors=\(err)  deduped=\(dd)"
            )
        }
        return lines
    }

    /// Add per-case diagnostic lines (the case query) to `lines`. Pulled
    /// out of `formatHumanReadable` so the verbose-off code path stays a
    /// tight table; call only when `verbose == true`.
    private func appendVerboseDiagnostics(
        for row: EvalCaseReport,
        into lines: inout [String]
    ) {
        if let query = row.query {
            lines.append("       · query: \"\(query)\"")
        }
    }

    /// One-line per-case perf annotation (`decode … TTFT … prefill …
    /// RAM … KV+…`), or nil when the row carried no telemetry. Static so
    /// the diff/scoreboard surfaces can reuse the exact same formatting.
    static func formatTelemetryLine(_ t: EvalCaseTelemetry?) -> String? {
        guard let t, !t.isEmpty else { return nil }
        var parts: [String] = []
        if let d = t.decodeTokensPerSecond { parts.append(String(format: "decode %.1f tok/s", d)) }
        if let ttft = t.ttftMs { parts.append(String(format: "TTFT %.0fms", ttft)) }
        if let action = t.firstActionMs {
            parts.append(String(format: "firstAction %.0fms", action))
        }
        if let p = t.prefillTokensPerSecond { parts.append(String(format: "prefill %.0f tok/s", p)) }
        if let ram = t.peakPhysFootprintMb { parts.append(String(format: "peakRAM %.0fMB", ram)) }
        if let cpu = t.meanCpuPercent {
            if let peak = t.peakCpuPercent, peak > cpu + 1 {
                parts.append(String(format: "CPU %.0f%%/peak %.0f%%", cpu, peak))
            } else {
                parts.append(String(format: "CPU %.0f%%", cpu))
            }
        }
        if let hits = t.kvPrefixHitsDelta {
            let misses = t.kvPrefixMissesDelta ?? 0
            parts.append("KV +\(hits)hit/+\(misses)miss")
        }
        if let evictions = t.pagedEvictionsDelta, evictions != 0 {
            parts.append("paged +\(evictions)evict")
        }
        if let ssmHits = t.ssmCompanionHitsDelta {
            let misses = t.ssmCompanionMissesDelta ?? 0
            let red = t.ssmCompanionReDerivesDelta ?? 0
            parts.append("SSM +\(ssmHits)hit/+\(misses)miss/+\(red)rederive")
        }
        if let l2Hits = t.diskL2HitsDelta {
            let stores = t.diskL2StoresDelta ?? 0
            let evictions = t.diskL2EvictionsDelta ?? 0
            if l2Hits != 0 || stores != 0 || evictions != 0 {
                parts.append("L2 +\(l2Hits)hit/+\(stores)store/+\(evictions)evict")
            }
        }
        if let prompt = t.promptTokensTotal {
            if let steps = t.modelSteps, steps > 0 {
                parts.append("ctx \(prompt) in/\(steps) step(s)")
            } else {
                parts.append("ctx \(prompt) in")
            }
        }
        if let peak = t.peakContextTokens { parts.append("peakCtx \(peak)") }
        if let tokens = t.completionTokens { parts.append("\(tokens) tok") }
        return parts.isEmpty ? nil : "perf: " + parts.joined(separator: "  ")
    }

    /// One-line "where do the tokens go" annotation from the attribution
    /// block: prompt/tool split, first-step cost, and the top contributors.
    /// Printed for PASSING rows too — the whole point of attribution is
    /// reading contributor cost without forcing a failure.
    static func formatContextLine(_ attribution: ContextAttribution?) -> String? {
        guard let a = attribution else { return nil }
        var parts: [String] = []
        parts.append("prompt \(a.systemPromptTokens) (static \(a.staticPrefixTokens))")
        parts.append("tools \(a.toolSchemaTokens)/\(a.tools.count)")
        if let memory = a.memoryTokens { parts.append("memory \(memory)") }
        if let first = a.firstStepInputTokens { parts.append("first-step \(first)") }
        if let history = a.history, history.toolResultTokens > 0 {
            parts.append("toolResults \(history.toolResultTokens)/\(history.toolResultCount)")
        }
        let top = a.topContributors(3)
        if !top.isEmpty {
            parts.append("top: " + top.map { "\($0.name)=\($0.tokens)" }.joined(separator: " "))
        }
        return "ctx-attr: " + parts.joined(separator: "  ")
    }

    /// Suite-wide perf rollup across every row that carried telemetry:
    /// mean decode tok/s, mean TTFT, and the peak-of-peak RAM. nil when
    /// no row sampled anything (deterministic-only suites print nothing).
    private func formatAggregatedTelemetry() -> [String]? {
        let telemetered = cases.compactMap(\.telemetry).filter { !$0.isEmpty }
        guard !telemetered.isEmpty else { return nil }
        var lines = ["[perf] (model-driven rows, suite-wide)"]
        let decodes = telemetered.compactMap(\.decodeTokensPerSecond)
        if !decodes.isEmpty {
            let mean = decodes.reduce(0, +) / Double(decodes.count)
            lines.append(
                String(
                    format: "  decode tok/s   mean=%.1f  min=%.1f  max=%.1f  (n=%d)",
                    mean,
                    decodes.min() ?? 0,
                    decodes.max() ?? 0,
                    decodes.count
                )
            )
        }
        let ttfts = telemetered.compactMap(\.ttftMs)
        if !ttfts.isEmpty {
            let mean = ttfts.reduce(0, +) / Double(ttfts.count)
            lines.append(
                String(
                    format: "  TTFT ms        mean=%.0f  min=%.0f  max=%.0f  (n=%d)",
                    mean,
                    ttfts.min() ?? 0,
                    ttfts.max() ?? 0,
                    ttfts.count
                )
            )
        }
        let firstActions = telemetered.compactMap(\.firstActionMs)
        if !firstActions.isEmpty {
            let mean = firstActions.reduce(0, +) / Double(firstActions.count)
            lines.append(
                String(
                    format: "  first action ms mean=%.0f  min=%.0f  max=%.0f  (n=%d)",
                    mean,
                    firstActions.min() ?? 0,
                    firstActions.max() ?? 0,
                    firstActions.count
                )
            )
        }
        let prefills = telemetered.compactMap(\.prefillTokensPerSecond)
        if !prefills.isEmpty {
            let mean = prefills.reduce(0, +) / Double(prefills.count)
            lines.append(String(format: "  prefill tok/s  mean=%.0f  (n=%d)", mean, prefills.count))
        }
        let promptToks = telemetered.compactMap(\.promptTokensTotal)
        if !promptToks.isEmpty {
            let mean = promptToks.reduce(0, +) / promptToks.count
            lines.append(
                "  ctx tok/task   mean=\(mean)  min=\(promptToks.min() ?? 0)  "
                    + "max=\(promptToks.max() ?? 0)  (n=\(promptToks.count))"
            )
        }
        let rams = telemetered.compactMap(\.peakPhysFootprintMb)
        if !rams.isEmpty {
            lines.append(String(format: "  peak RAM MB    max=%.0f  (n=%d)", rams.max() ?? 0, rams.count))
        }
        let cpus = telemetered.compactMap(\.meanCpuPercent)
        if !cpus.isEmpty {
            let mean = cpus.reduce(0, +) / Double(cpus.count)
            let peak = telemetered.compactMap(\.peakCpuPercent).max() ?? mean
            lines.append(
                String(format: "  CPU %%          mean=%.0f  peak=%.0f  (n=%d)", mean, peak, cpus.count)
            )
        }
        let kvHits = telemetered.compactMap(\.kvPrefixHitsDelta).reduce(0, +)
        let kvMisses = telemetered.compactMap(\.kvPrefixMissesDelta).reduce(0, +)
        let pagedEvictions = telemetered.compactMap(\.pagedEvictionsDelta).reduce(0, +)
        if kvHits != 0 || kvMisses != 0 || pagedEvictions != 0 {
            lines.append(
                "  KV prefix      +\(kvHits) hits  +\(kvMisses) misses  "
                    + "+\(pagedEvictions) paged evictions (suite-wide delta)"
            )
        }
        let ssmHits = telemetered.compactMap(\.ssmCompanionHitsDelta).reduce(0, +)
        let ssmMisses = telemetered.compactMap(\.ssmCompanionMissesDelta).reduce(0, +)
        let ssmReDerives = telemetered.compactMap(\.ssmCompanionReDerivesDelta).reduce(0, +)
        if ssmHits != 0 || ssmMisses != 0 || ssmReDerives != 0 {
            lines.append(
                "  SSM companion  +\(ssmHits) hits  +\(ssmMisses) misses  "
                    + "+\(ssmReDerives) rederives (suite-wide delta)"
            )
        }
        let l2Hits = telemetered.compactMap(\.diskL2HitsDelta).reduce(0, +)
        let l2Misses = telemetered.compactMap(\.diskL2MissesDelta).reduce(0, +)
        let l2Stores = telemetered.compactMap(\.diskL2StoresDelta).reduce(0, +)
        let l2Evictions = telemetered.compactMap(\.diskL2EvictionsDelta).reduce(0, +)
        if l2Hits != 0 || l2Misses != 0 || l2Stores != 0 || l2Evictions != 0 {
            lines.append(
                "  KV disk-L2     +\(l2Hits) hits  +\(l2Misses) misses  "
                    + "+\(l2Stores) stores  +\(l2Evictions) evictions (suite-wide delta)"
            )
        }
        return lines
    }
}
