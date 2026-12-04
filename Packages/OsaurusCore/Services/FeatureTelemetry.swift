//
//  FeatureTelemetry.swift
//  osaurus
//
//  Maps product KPI moments (the primary `message_sent` metric plus a small
//  set of engagement / feature-adoption signals) onto `TelemetryService`
//  events. Kept separate from the generic service — exactly like
//  `OnboardingTelemetry` — so the event names and property shapes the
//  dashboards query live in one auditable place and stay unit-testable.
//
//  Privacy posture (see docs/TELEMETRY.md): every event here is a count or a
//  low-cardinality enum. No prompts, completions, message text, tool
//  arguments, agent names, file paths, keys, or token counts are ever
//  attached. Built-in catalog identifiers (Foundation + local MLX model ids,
//  the `RemoteProviderType` enum) are safe to send verbatim; user-typed
//  remote model ids are reduced to `provider_type` + a salted hash and are
//  never sent in plaintext. All sends still flow through the opt-in,
//  consent-gated `TelemetryService.track`.
//

import Aptabase
import Foundation

/// Stable, privacy-reviewed dimensions for a single `message_sent` event.
///
/// Derived synchronously inside `ChatEngine` (a nonisolated step, no main-actor
/// hop) and `Sendable`, so it can be handed to the `@MainActor` emitter via a
/// fire-and-forget `Task` without blocking dispatch.
struct MessageTelemetryInfo: Sendable {
    /// Originating surface: a `sourceToken` value, or `workflow` /
    /// `subagent` / `synced_device` (see `messageSourceToken`).
    let source: String
    /// Inference backend category: `foundation` | `local` | `remote`.
    let modelSource: String
    /// Exact model id — ONLY populated for built-in `foundation`/`local`
    /// routes (curated catalog, non-identifying). `nil` for remote.
    let model: String?
    /// `foundation` | `mlx` | the `RemoteProviderType` raw value
    /// (`openai`/`anthropic`/`gemini`/...).
    let providerType: String
    /// Salted, truncated hash of the remote model id — remote routes only,
    /// `nil` otherwise. Lets distinct custom models be counted without the
    /// raw string.
    let modelHash: String?
    /// Whether this turn came from an autonomous agent run (the
    /// `/agents/{id}/run` endpoint). Plain completions and interactive Chat
    /// are `false`; agent runs are also counted in full by `agent_run`.
    let isAgent: Bool
    /// Whether the caller requested a streaming response.
    let stream: Bool
    /// The brain source recorded at onboarding (`local` | `hosted` |
    /// `provider_key`) or one of the explicit fallback tokens (`none` |
    /// `pre_choice` | `unknown`), attached only to chat-UI sends so the
    /// funnel can join the path choice to the first message. `nil` for
    /// non-chat sources. Low-cardinality closed enum — a chat-UI send
    /// always carries a value, so the dimension's coverage is total.
    let brainSource: String?
    /// What the request asked the model to do: `chat` for generative
    /// traffic, `embedding` when the resolved local bundle is an
    /// encoder-only model (see `localModelCapability`). Closed enum —
    /// future API families (e.g. `search`) extend it, so dashboards can
    /// segment by capability instead of maintaining model-name denylists.
    let capability: String

    init(
        source: String,
        modelSource: String,
        model: String?,
        providerType: String,
        modelHash: String?,
        isAgent: Bool,
        stream: Bool,
        brainSource: String? = nil,
        capability: String = "chat"
    ) {
        self.source = source
        self.modelSource = modelSource
        self.model = model
        self.providerType = providerType
        self.modelHash = modelHash
        self.isAgent = isAgent
        self.stream = stream
        self.brainSource = brainSource
        self.capability = capability
    }
}

/// Context that flows from where an action starts to where it lands, so the
/// landing event can say why it happened.
enum TelemetryContext {
    /// The `agent_created` origin for agents created inside this task. The
    /// outermost binding wins: a team seed that applies through
    /// `ConfigApplier` stays `team_seed`.
    @TaskLocal static var agentCreationOrigin: String?
}

@MainActor
enum FeatureTelemetry {
    private static var modelMemoryLimiter = ModelMemoryTelemetryLimiter()

    static func observeModelMemory(_ state: SwapPressureMonitor.State) {
        guard modelMemoryLimiter.shouldRecord(state) else { return }
        modelMemorySample(state)
    }

    /// Silent, coarse system observations. Host swap is not model attribution.
    /// The same consent gate as other feature events applies; no model/path,
    /// episode UUID, prompt, output or token counts leave the process.
    static func modelMemorySample(_ state: SwapPressureMonitor.State, service: TelemetryService = .shared) {
        guard !state.emulated, state.episodeID != nil, state.phase != .idle else { return }
        service.track(
            "model_memory_sample",
            [
                "phase": state.phase.rawValue,
                "severity": state.severity.rawValue,
                "host_swap_gib": ModelMemoryTelemetryBuckets.bytes(state.swapUsedBytes),
                "peak_swap_growth_gib": ModelMemoryTelemetryBuckets.bytes(UInt64(max(0, state.peakGrowthBytes))),
                "process_footprint_gib": ModelMemoryTelemetryBuckets.bytes(state.processFootprintBytes),
                "host_swapins_pages_s": ModelMemoryTelemetryBuckets.rate(state.swapinsPerSecond),
                "host_decompressions_pages_s": ModelMemoryTelemetryBuckets.rate(state.decompressionsPerSecond),
            ]
        )
    }

    /// A chat run ended without an answer: closed tokens only, never the
    /// model, the content, or byte counts (`total_memory_gb` already rides on
    /// every event). `phase` is set only for an interrupted run.
    static func runOutcome(
        _ outcome: ChatRunOutcome, local: Bool, phase: String? = nil, service: TelemetryService = .shared
    ) {
        var props: [String: Value] = [
            "kind": outcome.kind.rawValue, "cause": outcome.cause.rawValue, "local": local,
        ]
        if let pressure = outcome.memoryPressure { props["pressure"] = pressure }
        if !outcome.limitedBy.isEmpty { props["limited_by"] = outcome.limitedBy.sorted().joined(separator: ",") }
        if let phase { props["phase"] = phase }
        service.track("run_outcome", props)
    }

    /// The person used a run notice's remedy: `try_again`, `free_up_memory`,
    /// `open_setting`, or `continue`.
    static func runOutcomeRemedy(kind: String, remedy: String, service: TelemetryService = .shared) {
        service.track("run_outcome_remedy", ["kind": kind, "remedy": remedy])
    }

    // The `service` parameter defaults to the shared instance for app use;
    // tests inject a recording service to assert the exact event name and
    // properties each KPI moment produces.

    // MARK: - Engagement (primary)

    /// The headline metric: one top-level user/client-initiated chat request.
    /// Tool-loop continuations are intentionally excluded by the caller (see
    /// `ChatEngine`) so an agent's internal turns don't inflate the count.
    static func messageSent(_ info: MessageTelemetryInfo, service: TelemetryService = .shared) {
        var props: [String: Value] = [
            "source": info.source,
            "model_source": info.modelSource,
            "provider_type": info.providerType,
            "is_agent": info.isAgent,
            "stream": info.stream,
            "capability": info.capability,
        ]
        if let model = info.model { props["model"] = model }
        if let modelHash = info.modelHash { props["model_hash"] = modelHash }
        if let brainSource = info.brainSource { props["brain_source"] = brainSource }
        service.track("message_sent", props)
    }

    /// A new chat conversation was started from the UI. Engagement breadth
    /// signal; carries no titles or ids.
    static func chatSessionStarted(service: TelemetryService = .shared) {
        service.track("chat_session_started")
    }

    // MARK: - Brain source (onboarding → first message join)

    /// Persisted key holding the onboarding brain choice (`local` | `hosted` |
    /// `provider_key`). Read nonisolated by `messageInfo`; written on
    /// onboarding finish. `nonisolated` so the `ChatEngine` actor can read it
    /// without a main-actor hop.
    nonisolated static let brainSourceDefaultsKey = "ai.osaurus.onboarding.brain_source"

    // Explicit fallback tokens that keep the `brain_source` vocabulary
    // closed and its chat-UI coverage total. Before these existed the
    // dimension was simply omitted whenever no choice was persisted, which
    // left an unattributable gap in the dashboard (~20% of chat messages on
    // 0.22.x).

    /// An onboarding run ended without the user committing a brain on the
    /// Configure AI step (early close, or finishing without a selection).
    nonisolated static let brainSourceNone = "none"
    /// The install completed onboarding before the brain choice existed
    /// (0.19.x and earlier); stamped once at launch by
    /// `stampLegacyBrainSourceIfNeeded`.
    nonisolated static let brainSourcePreChoice = "pre_choice"
    /// Belt-and-suspenders: a chat-UI send with no persisted value at all
    /// (should be unreachable once the two writers above are in place).
    nonisolated static let brainSourceUnknown = "unknown"

    /// The brain source recorded at onboarding finish, or `nil` when no
    /// writer has run yet.
    nonisolated static func persistedBrainSource(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: brainSourceDefaultsKey)
    }

    /// Persist the onboarding brain choice so the next `message_sent` from the
    /// chat UI can carry the `brain_source` dimension. No-op for an empty/`nil`
    /// value so a half-finished run can't clobber a prior choice with "".
    static func recordOnboardingBrainSource(_ value: String?, defaults: UserDefaults = .standard) {
        guard let value, !value.isEmpty else { return }
        defaults.set(value, forKey: brainSourceDefaultsKey)
    }

    /// Record the explicit `none` token when an onboarding run ends without
    /// a brain commit. Writes only when no value exists yet, so neither a
    /// prior real choice nor a legacy `pre_choice` stamp is ever clobbered
    /// by a later run that was closed early.
    static func recordOnboardingBrainSourceAbsent(defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: brainSourceDefaultsKey) == nil else { return }
        defaults.set(brainSourceNone, forKey: brainSourceDefaultsKey)
    }

    /// One-time launch migration: installs that completed onboarding before
    /// the brain choice existed get an explicit `pre_choice` stamp, so their
    /// chat sends land in an attributable bucket instead of the historical
    /// coverage gap. A later re-run of onboarding with a real commit still
    /// overwrites it via `recordOnboardingBrainSource`. The key literal is
    /// `OnboardingService`'s completion flag.
    static func stampLegacyBrainSourceIfNeeded(defaults: UserDefaults = .standard) {
        guard defaults.bool(forKey: "hasCompletedOnboarding"),
            defaults.string(forKey: brainSourceDefaultsKey) == nil
        else { return }
        defaults.set(brainSourcePreChoice, forKey: brainSourceDefaultsKey)
    }

    // MARK: - Prepaid balance / top-up

    /// The user kicked off a credits top-up (a Checkout session was created and
    /// is about to open). Count only — no amount or identifiers.
    static func balanceTopUpInitiated(service: TelemetryService = .shared) {
        service.track("balance_topup_initiated")
    }

    /// A previously initiated top-up was confirmed by an observed balance
    /// increase after returning from Checkout (best-effort; not fired on mere
    /// sheet dismissal). Count only.
    static func balanceTopUpSucceeded(service: TelemetryService = .shared) {
        service.track("balance_topup_succeeded")
    }

    // MARK: - First-run activation

    // Bridges the gap the onboarding funnel can't see: `onboarding_completed`
    // fires, then nothing — did the user ever reach chat, and did they ever
    // send a message? Two one-shot events answer that. Both are persisted
    // flags (not in-memory) because the first message often happens in a
    // later session than the one that finished onboarding.

    /// Armed when onboarding completes; cleared when `first_time_chat_shown`
    /// fires. Scoping the event to an explicit arm (rather than "first chat
    /// window ever") keeps users who consented via the post-launch upgrade
    /// prompt — without a fresh onboarding run — out of the activation funnel.
    private static let firstChatShownPendingKey = "firstTimeChatShownPending"

    /// Set once `first_time_chat_shown` has fired, ever. Blocks re-arming so
    /// re-running onboarding (help button, version bump) can't fire it again.
    private static let firstChatShownTrackedKey = "firstTimeChatShownTracked"

    /// Set once `first_time_chat_used` has fired, ever.
    private static let firstChatUsedTrackedKey = "firstTimeChatUsedTracked"

    /// Arm the `first_time_chat_shown` one-shot. Called when onboarding
    /// completes (any path — the chat window opens right after both the
    /// finish CTA and an early close). No-op once the event has ever fired,
    /// keeping it strictly once per install.
    static func armFirstTimeChatShown(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: firstChatShownTrackedKey) else { return }
        defaults.set(true, forKey: firstChatShownPendingKey)
    }

    /// The first chat window became visible after completing onboarding.
    /// Call on every window show — the persisted arm + tracked flags make it
    /// emit at most once per install. No properties.
    static func firstTimeChatShown(
        service: TelemetryService = .shared,
        defaults: UserDefaults = .standard
    ) {
        guard defaults.bool(forKey: firstChatShownPendingKey) else { return }
        defaults.set(false, forKey: firstChatShownPendingKey)
        defaults.set(true, forKey: firstChatShownTrackedKey)
        service.track("first_time_chat_shown")
    }

    /// The first message this install ever sent from the chat UI. Call on
    /// every chat-UI send — the persisted flag makes it emit exactly once.
    /// No properties; the regular `message_sent` carries the dimensions.
    static func firstTimeChatUsed(
        service: TelemetryService = .shared,
        defaults: UserDefaults = .standard
    ) {
        guard !defaults.bool(forKey: firstChatUsedTrackedKey) else { return }
        defaults.set(true, forKey: firstChatUsedTrackedKey)
        service.track("first_time_chat_used")
    }

    /// An agent run was initiated. `source` is `http_api` (the
    /// `/agents/{id}/run` endpoint) or `dispatch` (background / scheduled /
    /// plugin dispatch). No agent id or name is attached.
    static func agentRun(source: String, service: TelemetryService = .shared) {
        service.track("agent_run", ["source": source])
    }

    /// An item that needed a person settled. Closed tokens only: the
    /// `AttentionKind`, the outcome, the surface that answered, and a wait
    /// bucket. Never the requester, agent, tool, or any text.
    static func attentionResolved(
        kind: AttentionKind,
        outcome: String,
        surface: AttentionSurface,
        wait: TimeInterval?,
        service: TelemetryService = .shared
    ) {
        service.track(
            "attention_resolved",
            [
                "kind": kind.rawValue,
                "outcome": outcome,
                "surface": surface.rawValue,
                "wait_bucket": waitBucket(wait),
            ]
        )
    }

    /// An item was delivered to one notification channel.
    static func notificationDelivered(
        kind: AttentionKind,
        channel: NotificationChannelID,
        service: TelemetryService = .shared
    ) {
        service.track("notification_delivered", ["kind": kind.rawValue, "channel": channel.rawValue])
    }

    nonisolated static func waitBucket(_ wait: TimeInterval?) -> String {
        guard let wait else { return "none" }
        switch wait {
        case ..<10: return "lt_10s"
        case ..<60: return "10_60s"
        case ..<300: return "1_5m"
        case ..<1800: return "5_30m"
        default: return "gte_30m"
        }
    }

    /// The model invoked `computer_use`. Fired at the registry permission
    /// gate — the single chokepoint every real invocation passes — BEFORE any
    /// refusal can happen, so the funnel's denominator is "attempts", not
    /// "runs that reached the loop". No properties: the goal, agent, and app
    /// are never sent.
    static func computerUseAttempt(service: TelemetryService = .shared) {
        service.track("computer_use_attempt")
    }

    /// A `computer_use` invocation was refused before its perceive→act loop
    /// started, so no `computer_use_run` will follow. `stage` is the closed
    /// `ComputerUseRefusalStage` token naming which pre-loop gate fired.
    /// Together with `computer_use_attempt` this makes a usage drop
    /// attributable: fewer attempts is demand, more refusals is a gate.
    static func computerUseRefused(
        stage: ComputerUseRefusalStage,
        service: TelemetryService = .shared
    ) {
        service.track("computer_use_refused", ["stage": stage.rawValue])
    }

    /// A Computer Use run finished. Every dimension is a coarse, non-identifying
    /// bucket or enum — never the goal text, app name, on-screen content, or
    /// raw counts. Full-fidelity per-app/per-tier analysis happens locally in
    /// the OsaurusEvals suite, not here. `outcome` is the `RunOutcome` token
    /// (`done` | `gave_up` | `dead_end` | `step_cap` | `interrupted` |
    /// `failed`).
    ///
    /// `route_used` is the dominant synthesized-input transport for the run
    /// (`none` when no input was posted); `done_without_change` flags a run
    /// the model declared `done` after acting at least once while the verify
    /// step never observed a view change — the "reported success, nothing
    /// happened" signature.
    static func computerUseRun(
        _ metrics: ComputerUseRunMetrics,
        outcome: String,
        service: TelemetryService = .shared
    ) {
        let props: [String: Value] = [
            "outcome": outcome,
            "max_tier": metrics.maxTier.rawValue,
            "steps_bucket": ComputerUseRunMetrics.countBucket(metrics.steps),
            "confirms_bucket": ComputerUseRunMetrics.countBucket(metrics.confirmsRequested),
            "ax_resolvable": ComputerUseRunMetrics.rateBucket(metrics.axResolvableRate),
            "verify_pass": ComputerUseRunMetrics.rateBucket(metrics.verifyPassRate),
            "had_dead_end": metrics.deadEnds > 0,
            "had_block": metrics.blocked > 0,
            "cloud_vision_used": metrics.cloudVisionUsed,
            "route_used": metrics.dominantRouteToken,
            "done_without_change": outcome == "done" && metrics.actsAttempted > 0
                && metrics.verifyChanged == 0,
            "unverified_acts_bucket": ComputerUseRunMetrics.countBucket(metrics.unverifiedActs),
        ]
        service.track("computer_use_run", props)
    }

    // MARK: - Lifecycle / retention

    /// The local server transitioned to running — an activation/retention
    /// signal. No port or address is attached.
    static func serverStarted(service: TelemetryService = .shared) {
        service.track("server_started")
    }

    // MARK: - Install cohort / age (retention without an identifier)

    // Aptabase never receives a user id from Osaurus and its own daily-user
    // hash rotates, so `app_launched` alone can't yield cohort retention.
    // Retention only needs COUNTS per (install cohort, install age), which a
    // locally persisted first-launch date provides with no identifier — the
    // same pattern as `brain_source` and `total_memory_gb`: a local fact
    // attached as a coarse dimension. Day-N retention for cohort W is
    // `count(daily_active | cohort=W, age=N) / count(daily_active | cohort=W, age=0)`.

    /// Persisted first-launch date. Written once by
    /// `stampFirstLaunchIfNeeded` and never overwritten.
    nonisolated static let firstLaunchDateKey = "ai.osaurus.telemetry.first_launch_date"

    /// Persisted provenance of `firstLaunchDateKey` (one of the closed
    /// `installCohortSource*` tokens below).
    nonisolated static let installCohortSourceKey = "ai.osaurus.telemetry.install_cohort_source"

    /// Calendar day (`yyyy-MM-dd`) on which `daily_active` last fired.
    private static let dailyActiveLastDayKey = "ai.osaurus.telemetry.daily_active_last_day"

    /// The stamp was written at the install's first-ever launch.
    nonisolated static let installCohortSourceInstall = "install"
    /// The install predates this dimension; the date is the earliest
    /// filesystem birth time of the data roots (day-level precision).
    nonisolated static let installCohortSourceInferred = "inferred"
    /// The install predates this dimension and no data root could be
    /// inspected; the stamp is the launch that introduced the dimension.
    nonisolated static let installCohortSourceUnknown = "unknown"

    /// Ages at or above this many days collapse into the `installAgeCapLabel`
    /// bucket so the dimension stays bounded.
    nonisolated static let installAgeCapDays = 365
    nonisolated static let installAgeCapLabel = "365+"

    /// ISO-8601 calendar in the user's current time zone: cohorts and ages
    /// are computed on the user's local day boundaries, matching what
    /// "came back the next day" means to them.
    nonisolated static let installCalendar: Calendar = {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .current
        return calendar
    }()

    /// Birth times of the on-disk data roots, used to back-date installs
    /// that predate this dimension. Two `stat` calls: the active root
    /// (`~/.osaurus`) and the retired Application Support root, which
    /// `OsaurusPaths.migrateLegacyApplicationSupportRootIfNeeded` copies
    /// but never deletes — the copy gives `~/.osaurus` a fresh birth time,
    /// so the older legacy root is the truthful anchor for those installs.
    /// No Keychain, no database open. Missing paths are simply absent.
    nonisolated static func defaultInstallBirthDates() -> [Date] {
        let fm = FileManager.default
        var candidates: [URL] = [OsaurusPaths.root()]
        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            candidates.append(support.appendingPathComponent("com.dinoki.osaurus", isDirectory: true))
        }
        return candidates.compactMap { url in
            try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
        }
    }

    /// One-time launch stamp. Resolution order, first hit wins:
    ///   1. Fresh install (onboarding never completed): `now`, `install`.
    ///   2. Existing install: earliest data-root birth time, `inferred`.
    ///   3. Existing install with no readable data root: `now`, `unknown`.
    /// Never re-stamps, so re-running onboarding or a later upgrade can't
    /// move a user between cohorts. Birth times in the future are ignored
    /// (a clock skew can't produce a negative age). The freshness key is
    /// `OnboardingService`'s completion flag.
    static func stampFirstLaunchIfNeeded(
        now: Date = Date(),
        birthDates: () -> [Date] = defaultInstallBirthDates,
        defaults: UserDefaults = .standard
    ) {
        guard defaults.object(forKey: firstLaunchDateKey) == nil else { return }

        let isFreshInstall = !defaults.bool(forKey: "hasCompletedOnboarding")
        if isFreshInstall {
            defaults.set(now, forKey: firstLaunchDateKey)
            defaults.set(installCohortSourceInstall, forKey: installCohortSourceKey)
            return
        }

        if let earliest = birthDates().filter({ $0 <= now }).min() {
            defaults.set(earliest, forKey: firstLaunchDateKey)
            defaults.set(installCohortSourceInferred, forKey: installCohortSourceKey)
        } else {
            defaults.set(now, forKey: firstLaunchDateKey)
            defaults.set(installCohortSourceUnknown, forKey: installCohortSourceKey)
        }
    }

    /// The persisted first-launch date, or `nil` before the stamp has run.
    nonisolated static func persistedFirstLaunchDate(defaults: UserDefaults = .standard) -> Date? {
        defaults.object(forKey: firstLaunchDateKey) as? Date
    }

    /// ISO week the install belongs to, e.g. `2026-W38`. ~52 values per year.
    nonisolated static func installCohort(
        firstLaunch: Date,
        calendar: Calendar = installCalendar
    ) -> String {
        let components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: firstLaunch)
        let year = components.yearForWeekOfYear ?? 0
        let week = components.weekOfYear ?? 0
        return String(format: "%04d-W%02d", year, week)
    }

    /// Whole calendar days between the first launch and `now` on the
    /// calendar's day boundaries (not raw seconds, so a launch at 23:59 and
    /// one at 00:01 are one day apart). Clamped at zero and capped at
    /// `installAgeCapLabel`.
    nonisolated static func installAgeDays(
        firstLaunch: Date,
        now: Date,
        calendar: Calendar = installCalendar
    ) -> String {
        let start = calendar.startOfDay(for: firstLaunch)
        let end = calendar.startOfDay(for: now)
        let days = max(0, calendar.dateComponents([.day], from: start, to: end).day ?? 0)
        return days >= installAgeCapDays ? installAgeCapLabel : String(days)
    }

    /// The three retention dimensions for the current install, or `nil`
    /// before `stampFirstLaunchIfNeeded` has run (callers must stamp first;
    /// emitting without the props would silently reopen a coverage gap).
    nonisolated static func installProps(
        now: Date = Date(),
        calendar: Calendar = installCalendar,
        defaults: UserDefaults = .standard
    ) -> [String: Value]? {
        guard let firstLaunch = persistedFirstLaunchDate(defaults: defaults) else { return nil }
        let source = defaults.string(forKey: installCohortSourceKey) ?? installCohortSourceUnknown
        return [
            "install_cohort": installCohort(firstLaunch: firstLaunch, calendar: calendar),
            "install_age_days": installAgeDays(firstLaunch: firstLaunch, now: now, calendar: calendar),
            "install_cohort_source": source,
        ]
    }

    /// Emits `daily_active` at most once per local calendar day per install,
    /// carrying the three retention dimensions. Gated by a persisted
    /// last-emitted-day key so launch frequency can't inflate the count and
    /// no dependence on Aptabase's IP/UA daily-user hash is needed. Silent
    /// until the install has been stamped.
    static func dailyActive(
        now: Date = Date(),
        calendar: Calendar = installCalendar,
        service: TelemetryService = .shared,
        defaults: UserDefaults = .standard
    ) {
        guard let props = installProps(now: now, calendar: calendar, defaults: defaults) else { return }
        let today = dayToken(now, calendar: calendar)
        guard defaults.string(forKey: dailyActiveLastDayKey) != today else { return }
        defaults.set(today, forKey: dailyActiveLastDayKey)
        service.track("daily_active", props)
    }

    /// `yyyy-MM-dd` in the calendar's time zone; only ever compared for
    /// equality, never sent.
    nonisolated private static func dayToken(_ date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }

    /// A sandbox VM boot reached `.running`. `kind` is the closed
    /// `SandboxBootSample.BootKind` token (`cold` | `warm` |
    /// `warmFallback`); `durationBucket` is a coarse
    /// `SandboxStartupMetricsStore.latencyBucket` value; `dominantPhase` is
    /// one of `SandboxBootSample.dominantPhases`. Raw durations, image
    /// digests, and agent identity are never attached — full fidelity stays
    /// in the local startup-metrics file.
    static func sandboxBoot(
        kind: String,
        durationBucket: String,
        dominantPhase: String,
        service: TelemetryService = .shared
    ) {
        service.track(
            "sandbox_boot",
            [
                "kind": kind,
                "duration_bucket": durationBucket,
                "dominant_phase": dominantPhase,
            ]
        )
    }

    /// The sandbox VM restarted so another agent could join the pod (pod
    /// membership is fixed at boot). `waitBucket` is a
    /// `SandboxStartupMetricsStore.latencyBucket` value for how long the
    /// restart waited on other agents' work; `interruptedWork` is whether
    /// that work was still running when the wait gave up.
    static func sandboxMembershipRestart(
        waitBucket: String,
        interruptedWork: Bool,
        service: TelemetryService = .shared
    ) {
        service.track(
            "sandbox_membership_restart",
            [
                "wait_bucket": waitBucket,
                "interrupted_work": interruptedWork,
            ]
        )
    }

    /// A sandbox startup or per-agent provisioning failure. Every property is
    /// a closed, low-cardinality token produced by the registrar; never pass
    /// through an error message, path, domain, environment value, or agent id.
    ///
    /// - `errorClass`: one of `SandboxToolRegistrar.failureErrorClasses`.
    /// - `trigger`: `SandboxToolRegistrar.RegistrationTrigger` raw value.
    /// - `coldStart`: whether the attempt was a first-run cold provision.
    /// - `ownerState`: `vmnet_in_use` only, `SandboxVMOwnershipLease.OwnerState`.
    /// - `bootstrapStep`: failed script step, `SandboxProvisionStepError.BootstrapStep`.
    static func sandboxProvisionFailure(
        category: String,
        backend: String,
        phase: String,
        errorClass: String,
        trigger: String,
        coldStart: Bool,
        ownerState: String? = nil,
        bootstrapStep: String? = nil,
        service: TelemetryService = .shared
    ) {
        var props: [String: Value] = [
            "category": category,
            "backend": backend,
            "phase": phase,
            "error_class": errorClass,
            "trigger": trigger,
            "cold_start": coldStart,
        ]
        if let ownerState { props["owner_state"] = ownerState }
        if let bootstrapStep { props["bootstrap_step"] = bootstrapStep }
        service.track("sandbox_provision_failure", props)
    }

    // MARK: - Feature adoption / scope

    /// A model finished downloading. The model id comes from the curated
    /// catalog so it is safe to send; the rest are coarse, non-identifying
    /// descriptors.
    static func modelDownloaded(
        model: String,
        parameterCount: String?,
        quantization: String?,
        isVLM: Bool,
        service: TelemetryService = .shared
    ) {
        var props: [String: Value] = [
            "model": model,
            "is_vlm": isVLM,
        ]
        if let parameterCount { props["param_count"] = parameterCount }
        if let quantization { props["quantization"] = quantization }
        service.track("model_downloaded", props)
    }

    /// A remote inference provider was configured. Only the provider TYPE (a
    /// closed enum) is sent — never the user-chosen provider name, URL, or
    /// key.
    static func remoteProviderAdded(providerType: String, service: TelemetryService = .shared) {
        service.track("remote_provider_added", ["provider_type": providerType])
    }

    /// An MCP (tool) provider was configured. Only the transport kind
    /// (`http` | `stdio`) is sent — never the command, URL, or args.
    static func mcpProviderAdded(transport: String, service: TelemetryService = .shared) {
        service.track("mcp_provider_added", ["transport": transport])
    }

    /// A user-created agent was added. `numberOfAgents` is the total number
    /// of agents on the install after this one was added (built-in included),
    /// so the dashboard can derive how many agents users typically keep.
    /// `origin` is `user` (New Agent, setup wizard), `team_seed` (the day-one
    /// team or a discovery), `template_install`, `import`, `config` (the
    /// Configurator, admin API, or a phone-approved apply), or `plugin`. No
    /// name, prompt, or configuration.
    static func agentCreated(numberOfAgents: Int, origin: String = "user", service: TelemetryService = .shared) {
        service.track("agent_created", ["number_of_agents": numberOfAgents, "origin": origin])
    }

    /// The `agent_created` origin for a `ConfigApplier` apply.
    nonisolated static func agentCreationOrigin(for caller: ConfigChangeCaller?) -> String {
        switch caller {
        case .templateInstall: return "template_install"
        case .fileImport: return "import"
        default: return "config"
        }
    }

    /// A New Agent chat opened. `source` is a closed token (`agents_page`,
    /// `discovery`, `deeplink`).
    static func agentCreationStarted(source: String, service: TelemetryService = .shared) {
        service.track("agent_creation_started", ["source": source])
    }

    /// Create in a New Agent chat saved the agent. Counts only: how many
    /// messages the user sent the Configurator, how many fields they edited
    /// in the panel, and whether setup needed the wizard first.
    static func agentCreationFinished(
        userMessages: Int, editedFields: Int, neededSetup: Bool, service: TelemetryService = .shared
    ) {
        service.track(
            "agent_creation_finished",
            ["user_messages": userMessages, "edited_fields": editedFields, "needed_setup": neededSetup])
    }

    /// The Configurator's first change to a New Agent draft.
    static func agentCreationDrafted(service: TelemetryService = .shared) {
        service.track("agent_creation_drafted", [:])
    }

    /// The first hand edit of one panel field in a draft. `field` is the
    /// field's fixed id (name, model, tools, ...), never its value.
    static func agentCreationEdited(field: String, service: TelemetryService = .shared) {
        service.track("agent_creation_edited", ["field": field])
    }

    /// A New Agent chat closed before Create. The draft stays resumable;
    /// counts only.
    static func agentCreationAbandoned(touchedFields: Int, service: TelemetryService = .shared) {
        service.track("agent_creation_abandoned", ["touched_fields": touchedFields])
    }

    // MARK: - Settings engagement

    /// The management (settings) window was opened, or the user switched to
    /// another settings tab while it was open. `tab` is the stable token from
    /// `settingsTabToken`; `before_first_message` marks visits that happen
    /// before this install ever sent a chat message — the dimension that
    /// tests whether early settings detours depress activation. Never fired
    /// by the hidden launch-time window prewarm; only real opens/switches
    /// reach the two call sites. No setting names or values are attached.
    static func settingsOpened(
        tab: ManagementTab,
        service: TelemetryService = .shared,
        defaults: UserDefaults = .standard
    ) {
        service.track(
            "settings_opened",
            [
                "tab": settingsTabToken(tab),
                "before_first_message": !defaults.bool(forKey: firstChatUsedTrackedKey),
            ]
        )
    }

    /// Stable, snake_case analytics token for a settings tab. Decoupled from
    /// `ManagementTab.rawValue` (a persisted UI identifier) and from the
    /// localized display label, so neither a sidebar rename nor an id
    /// migration can silently shift the dashboard vocabulary.
    nonisolated static func settingsTabToken(_ tab: ManagementTab) -> String {
        switch tab {
        case .settings: return "general"
        case .chat: return "chat"
        case .voice: return "voice"
        case .orchestrator: return "orchestrator"
        case .architect: return "architect"
        case .configurator: return "configurator"
        case .delegation: return "delegation"
        case .models: return "models"
        case .providers: return "providers"
        case .imageGeneration: return "image_generation"
        case .agents: return "agents"
        case .agentChannels: return "agent_channels"
        case .agentRuntimes: return "agent_runtimes"
        case .memory: return "memory"
        case .projects: return "projects"
        case .knowledge: return "knowledge"
        case .tools: return "tools"
        case .search: return "search"
        case .skills: return "skills"
        case .commands: return "commands"
        case .workflows: return "workflows"
        case .automations: return "automations"
        case .approvals: return "approvals"
        case .tasks: return "tasks"
        case .sandbox: return "sandbox"
        case .computerUse: return "computer_use"
        case .browser: return "browser"
        case .server: return "server"
        case .privacy: return "privacy"
        case .permissions: return "permissions"
        case .identity: return "identity"
        case .credits: return "credits"
        case .workspaces: return "workspaces"
        case .access: return "access"
        case .devices: return "devices"
        case .connect: return "connect"
        case .insights: return "insights"
        case .modelDefaults: return "model_defaults"
        case .keys: return "keys"
        case .home: return "home"
        }
    }

    // MARK: - Router-served announcements (one-shot per slug)

    /// A router announcement dialog was presented. Keyed by `slug` (the
    /// dismissal key) so an announcement's shown/clicked counts survive
    /// operator reschedules and copy edits under the same slug.
    static func announcementShown(
        slug: String,
        service: TelemetryService = .shared
    ) {
        service.track("announcement_shown", ["slug": slug])
    }

    /// The user acted on a router announcement dialog. `action` is a closed
    /// enum token: `dismiss` (Close, Escape, outside click) or `cta`
    /// (one of the operator-defined buttons; `cta_kind` is `external_url`
    /// or `deeplink` and `cta_index` its 0-based position).
    static func announcementClicked(
        slug: String,
        action: String,
        ctaKind: String? = nil,
        ctaIndex: Int? = nil,
        service: TelemetryService = .shared
    ) {
        var props: [String: Value] = ["slug": slug, "action": action]
        if let ctaKind { props["cta_kind"] = ctaKind }
        if let ctaIndex { props["cta_index"] = ctaIndex }
        service.track("announcement_clicked", props)
    }

    // MARK: - Import history prompt (post-onboarding, one-shot)

    /// The one-time post-onboarding import-history prompt was presented
    /// to a brand-new user. Count only.
    static func importHistoryPromptShown(service: TelemetryService = .shared) {
        service.track("import_history_prompt_shown")
    }

    /// The user dismissed the import-history prompt. `action` is a closed
    /// two-value enum token: `import` (opened the file picker) or `skip`
    /// (Skip button, corner X, Escape, or outside click).
    static func importHistoryPromptClicked(
        action: String,
        service: TelemetryService = .shared
    ) {
        service.track("import_history_prompt_clicked", ["action": action])
    }

    /// A chat-history import saved at least one conversation. `source` is a
    /// closed entry-point token: `sidebar`, `onboarding_prompt`, or
    /// `discovery`.
    /// Counts only — never file names, provider formats, or content.
    static func chatHistoryImported(
        source: String,
        imported: Int,
        duplicates: Int,
        unreadable: Int,
        failedFiles: Int,
        service: TelemetryService = .shared
    ) {
        service.track(
            "chat_history_imported",
            [
                "source": source,
                "imported": imported,
                "duplicates": duplicates,
                "unreadable": unreadable,
                "failed_files": failedFiles,
            ]
        )
    }

    // MARK: - Discovery

    /// The discovery setting changed. Boolean only.
    /// `source` is `settings`, `greeting` (Skip setup under a new chat's
    /// greeting), or `undo` (its toast's Undo).
    static func discoveryToggled(enabled: Bool, source: String = "settings", service: TelemetryService = .shared) {
        service.track("discovery_toggled", ["enabled": enabled, "source": source])
    }

    /// Set Up Osaurus was opened. `source` is `menu` or `settings`;
    /// `remaining` is how many items it listed.
    static func setUpOsaurusOpened(source: String, remaining: Int, service: TelemetryService = .shared) {
        service.track("set_up_osaurus_opened", ["source": source, "remaining": remaining])
    }

    /// The day-one team was created. `source` is `fresh_install` (end of
    /// onboarding), `classic_upgrade` (the upgrade screen after updating
    /// from Classic), or `starter_agents` (Settings' Create Starter Agents).
    /// Counts and a bool only; no teammate names or workflow ids.
    static func teamSeeded(
        source: String,
        teammates: Int,
        workflows: Int,
        developerMac: Bool,
        service: TelemetryService = .shared
    ) {
        service.track(
            "team_seeded",
            ["source": source, "teammates": teammates, "workflows": workflows, "developer_mac": developerMac])
    }

    /// Raptor 0.7 landed after the Classic upgrade screen started its
    /// download, and `agents` agents on a retired Raptor moved to it.
    static func raptorUpgradeApplied(agents: Int, service: TelemetryService = .shared) {
        service.track("raptor_upgrade_applied", ["agents": agents])
    }

    // MARK: - Workflows

    /// A workflow run began. `caller` is the `WorkflowCaller.Kind` token
    /// (`agent`, `orchestrator`, `user`, `test`, `workflow`, `event`).
    static func workflowRunStarted(caller: String, resumed: Bool, service: TelemetryService = .shared) {
        service.track("workflow_run_started", ["caller": caller, "resumed": resumed])
    }

    /// Why a run failed, in closed tokens. `kind` is the
    /// `NodeRunFailure.kind`, `errorType` the Swift type (and case) that
    /// raised it, `fixIn` the `NodeRunFailure.FixIn`. `stepKind` and the
    /// model fields are nil when the failure was not on a step, or the step
    /// has no model slot.
    struct WorkflowRunFailure: Equatable, Sendable {
        var stage: String
        var kind: String
        var errorType: String
        var fixIn: String
        var stepKind: String?
        var stepsDone: Int
        var modelSource: String?
        var providerType: String?
        /// A delegated step's `SubagentFailureReason` token.
        var subagentReason: String? = nil
        /// `helper_<worker>`, `custom`, or `workspace` for an agent step.
        var agentTarget: String? = nil
        /// A built-in tool or step kind, else `other`.
        var toolName: String? = nil
        /// The failed step's position in the run.
        var failedNodeIndex: Int? = nil
        /// The `SystemPermission` a tool step lacked, and how the person
        /// answered (`declined`, `not_now`, `not_answered`, `add_only`).
        var permission: String? = nil
        var permissionOutcome: String? = nil
    }

    /// A workflow run's task ended. `status` is the `WorkflowRunStatus`
    /// token; `duration_bucket` uses the `waitBucket` buckets and, for a
    /// resumed run, counts only this launch. `run_kind` is `installed`,
    /// `wrapper`, `ephemeral`, or `test`; `since_launch_bucket` is how long
    /// after the app launched the run started; `node_count` buckets its
    /// steps; `trigger` is the `EventSourceKind` token when an event started
    /// it. A failed run adds the `failure_*` fields.
    static func workflowRunFinished(
        caller: String,
        status: String,
        duration: TimeInterval?,
        runKind: String = "installed",
        resumed: Bool = false,
        retry: Bool = false,
        sinceLaunch: TimeInterval? = nil,
        nodeCount: Int? = nil,
        trigger: String? = nil,
        failure: WorkflowRunFailure? = nil,
        service: TelemetryService = .shared
    ) {
        var props: [String: Value] = [
            "caller": caller, "status": status, "duration_bucket": waitBucket(duration),
            "run_kind": runKind, "resumed": resumed, "retry": retry,
        ]
        if let sinceLaunch { props["since_launch_bucket"] = sinceLaunchBucket(sinceLaunch) }
        if let nodeCount { props["node_count"] = countBucket(nodeCount) }
        if let trigger { props["trigger"] = closedToken(trigger, maxLength: 32, allowsUppercase: false) }
        if let failure {
            props["failure_stage"] = failure.stage
            props["failure_kind"] = closedToken(failure.kind, maxLength: 40, allowsUppercase: false)
            props["error_type"] = closedToken(failure.errorType, maxLength: 64, allowsUppercase: true)
            props["fix_in"] = failure.fixIn
            props["steps_done"] = countBucket(failure.stepsDone)
            if let step = failure.stepKind { props["step_kind"] = step }
            if let source = failure.modelSource { props["model_source"] = source }
            if let provider = failure.providerType { props["provider_type"] = provider }
            if let reason = failure.subagentReason {
                props["subagent_reason"] = closedToken(reason, maxLength: 32, allowsUppercase: false)
            }
            if let target = failure.agentTarget {
                props["agent_target"] = closedToken(target, maxLength: 32, allowsUppercase: false)
            }
            if let tool = failure.toolName { props["tool_name"] = closedToken(tool, maxLength: 64, allowsUppercase: false) }
            if let index = failure.failedNodeIndex { props["failed_node_index"] = countBucket(index) }
            if let permission = failure.permission {
                props["permission"] = closedToken(permission, maxLength: 32, allowsUppercase: true)
            }
            if let outcome = failure.permissionOutcome {
                props["permission_outcome"] = closedToken(outcome, maxLength: 32, allowsUppercase: false)
            }
        }
        service.track("workflow_run_finished", props)
    }

    /// A request to run a workflow was turned away before a run started.
    /// `caller` is the `WorkflowCaller.Kind` token; `target` is `installed`,
    /// `wrapper`, `prepared`, `hosted` (a teammate's workflow link), or
    /// `unknown` (the name matched nothing); `reason` is one of `needs_setup`,
    /// `no_model`, `missing_keys`, `agent_unavailable`, `invalid_input`,
    /// `not_installed`, `not_visible`, `not_enabled`,
    /// `not_open_to_teammates`, `unknown_workflow`. `agent_target` names a
    /// wrapper's agent as `workflow_run_finished` does; `setup_blocker` is
    /// `model`, `working_folder`, `system_permission`, or `other` for a
    /// setup refusal; `since_launch_bucket` is how long after the app
    /// launched it came.
    static func workflowRunRefused(
        caller: String, target: String, reason: String, agentTarget: String? = nil, setupBlocker: String? = nil,
        sinceLaunch: TimeInterval = max(0, Date().timeIntervalSince(ProcessLaunch.date)),
        service: TelemetryService = .shared
    ) {
        var props: [String: Value] = [
            "caller": caller, "target": target, "reason": reason,
            "since_launch_bucket": sinceLaunchBucket(sinceLaunch),
        ]
        if let agentTarget { props["agent_target"] = closedToken(agentTarget, maxLength: 32, allowsUppercase: false) }
        if let setupBlocker { props["setup_blocker"] = setupBlockerToken(setupBlocker) }
        service.track("workflow_run_refused", props)
    }

    /// A blocking setup item's `TemplateRequirement.Kind` token, folded to
    /// the `setup_blocker` set.
    nonisolated static func setupBlockerToken(_ kind: String) -> String {
        switch kind {
        case TemplateRequirement.Kind.model.rawValue, TemplateRequirement.Kind.mediaModel.rawValue: return "model"
        case TemplateRequirement.Kind.workingFolder.rawValue, TemplateRequirement.Kind.folder.rawValue:
            return "working_folder"
        case TemplateRequirement.Kind.systemPermission.rawValue: return "system_permission"
        default: return "other"
        }
    }

    nonisolated static func sinceLaunchBucket(_ interval: TimeInterval) -> String {
        switch interval {
        case ..<120: return "lt_2m"
        case ..<600: return "2_10m"
        case ..<3600: return "10_60m"
        case ..<21_600: return "1_6h"
        default: return "gte_6h"
        }
    }

    nonisolated static func countBucket(_ count: Int) -> String {
        switch count {
        case ..<1: return "0"
        case 1: return "1"
        case 2...5: return "2_5"
        default: return "6_plus"
        }
    }

    /// `raw` when it is an identifier-shaped token (letters, digits, `_`,
    /// and `.` when uppercase is allowed, as in `Type.case`), else `other`.
    /// Failure kinds and error types are closed in code, but a plugin's
    /// envelope `kind` is not, so free text never reaches the wire.
    nonisolated static func closedToken(_ raw: String, maxLength: Int, allowsUppercase: Bool) -> String {
        guard !raw.isEmpty, raw.count <= maxLength, let first = raw.unicodeScalars.first,
            CharacterSet.letters.contains(first), first.isASCII
        else { return "other" }
        let ok = raw.unicodeScalars.allSatisfy { scalar in
            guard scalar.isASCII else { return false }
            switch scalar {
            case "a"..."z", "0"..."9", "_": return true
            case "A"..."Z", ".": return allowsUppercase
            default: return false
            }
        }
        return ok ? raw : "other"
    }

    /// A workflow draft was created. `origin` is `blank` (new in the
    /// Architect), `edit` (a saved workflow opened in the Architect), or
    /// `inline` (a chat handed a task to the Architect).
    static func workflowDraftStarted(origin: String, service: TelemetryService = .shared) {
        service.track("workflow_draft_started", ["origin": origin])
    }

    /// The Workflows surface came on screen. `page` is `home`, `workflow`,
    /// `run`, `new`, `workspace`, or `activity`.
    static func workflowsOpened(page: String, service: TelemetryService = .shared) {
        service.track("workflows_opened", ["page": page])
    }

    // MARK: - Automations

    /// An automation was created. `trigger` is the `EventSourceKind` token;
    /// `origin` is `user` (Settings or the editor) or `config`
    /// (`osaurus_config`, including onboarding's Turn On).
    static func automationCreated(trigger: String, origin: String, service: TelemetryService = .shared) {
        service.track("automation_created", ["trigger": trigger, "origin": origin])
    }

    /// An automation run settled. `status` is the `EventRunStatus` token;
    /// filtered and duplicate deliveries never reach this. `action` is the
    /// `EventActionKind` token; `reason` the run's machine reason (its part
    /// before any `:`). A failed workflow action adds its run's
    /// `failure_kind` and `error_type`.
    static func automationRunFinished(
        trigger: String, status: String, action: String? = nil, reason: String? = nil,
        failure: NodeRunFailure? = nil, service: TelemetryService = .shared
    ) {
        var props: [String: Value] = ["trigger": trigger, "status": status]
        if let action { props["action"] = action }
        if let reason, let head = reason.split(separator: ":").first {
            props["reason"] = closedToken(String(head), maxLength: 40, allowsUppercase: false)
        }
        if let failure {
            props["failure_kind"] = closedToken(failure.kind, maxLength: 40, allowsUppercase: false)
            props["error_type"] = closedToken(
                failure.errorType.isEmpty ? "unknown" : failure.errorType, maxLength: 64, allowsUppercase: true)
        }
        service.track("automation_run_finished", props)
    }

    // MARK: - Phone

    /// A phone finished pairing with this Mac. No device name or id.
    static func phonePaired(service: TelemetryService = .shared) {
        service.track("phone_paired")
    }

    /// The paired phone was removed. `via` is `mac` (revoked here) or
    /// `phone` (the phone unpaired itself).
    static func phoneUnpaired(via: String, service: TelemetryService = .shared) {
        service.track("phone_unpaired", ["via": via])
    }

    /// Another device joined this Mac's Sync account. `platform` is
    /// `iphone` or `other`; no device name or key.
    static func syncDevicePaired(platform: String, service: TelemetryService = .shared) {
        service.track("sync_device_paired", ["platform": platform])
    }

    /// A device was removed from Sync; `rotated_keys` when the account's
    /// keys were replaced with it.
    static func syncDeviceRemoved(rotatedKeys: Bool, service: TelemetryService = .shared) {
        service.track("sync_device_removed", ["rotated_keys": rotatedKeys])
    }

    // MARK: - Templates

    /// A workflow or agent was published to the registry. `kind` is
    /// `workflow` or `agent`; `visibility` is the `WorkflowVisibility`
    /// token; `bundled_published` counts the workflows an agent share
    /// published with it.
    static func templateShared(
        kind: String,
        visibility: String,
        bundledPublished: Int = 0,
        service: TelemetryService = .shared
    ) {
        service.track(
            "template_shared", ["kind": kind, "visibility": visibility, "bundled_published": bundledPublished])
    }

    /// An import was saved from the review sheet. `kind` is the
    /// `TemplateKind` token; `origin` is `registry` (downloaded from the
    /// store, a link, or a workspace catalog) or `file`; `result` is `new`,
    /// `update`, `copy`, `replace`, `older`, or `already_present`.
    static func templateImported(kind: String, origin: String, result: String, service: TelemetryService = .shared) {
        service.track("template_imported", ["kind": kind, "origin": origin, "result": result])
    }

    // MARK: - Account and keys

    /// A website asked to sign in with Osaurus. `outcome` is `signed_in`,
    /// `answered_error`, or `rejected_locally`. Never the site or account.
    static func loginWithOsaurus(outcome: String, service: TelemetryService = .shared) {
        service.track("login_with_osaurus", ["outcome": outcome])
    }

    /// An access key was created. No key, label, or scope.
    static func accessKeyCreated(service: TelemetryService = .shared) {
        service.track("access_key_created")
    }

    /// An access key was revoked.
    static func accessKeyRevoked(service: TelemetryService = .shared) {
        service.track("access_key_revoked")
    }

    /// A new credential was saved. `scope` is `shared` or `agent`; `origin`
    /// is the `CredentialOrigin` token. Never the key name or value; legacy
    /// imports and updates of an existing credential are not counted.
    static func credentialSaved(scope: String, origin: String, service: TelemetryService = .shared) {
        service.track("credential_saved", ["scope": scope, "origin": origin])
    }

    /// A credential was deleted (not the bulk removal when an agent is
    /// deleted). `scope` as for `credential_saved`.
    static func credentialDeleted(scope: String, service: TelemetryService = .shared) {
        service.track("credential_deleted", ["scope": scope])
    }

    // MARK: - Instances, Workspaces, and Sharing

    // Instances were called Spaces; their events keep the `space_` names.

    /// An Instance was created. No name.
    static func instanceCreated(service: TelemetryService = .shared) {
        service.track("space_created")
    }

    /// The user confirmed switching to another Instance (the app relaunches).
    static func instanceSwitched(service: TelemetryService = .shared) {
        service.track("space_switched")
    }

    /// An Instance was deleted. `mode` is `immediate` or `after_relaunch`.
    static func instanceDeleted(mode: String, service: TelemetryService = .shared) {
        service.track("space_deleted", ["mode": mode])
    }

    /// A workspace was created. `via` is `direct`, `checkout` (after a
    /// browser purchase), or `activation_code`. No name or price.
    static func workspaceCreated(via: String, service: TelemetryService = .shared) {
        service.track("workspace_created", ["via": via])
    }

    /// The user joined a workspace with a code.
    static func workspaceJoined(service: TelemetryService = .shared) {
        service.track("workspace_joined")
    }

    /// An agent was shared into a workspace.
    static func workspaceAgentShared(service: TelemetryService = .shared) {
        service.track("workspace_agent_shared")
    }

    /// A guest's access to one of this Mac's agents was revoked. `state` is
    /// `active` (a guest who had connected) or `unused_link`.
    static func guestAccessRevoked(state: String, service: TelemetryService = .shared) {
        service.track("guest_access_revoked", ["state": state])
    }

    /// Another person's agent was added from a guest link.
    static func sharedAgentAdded(service: TelemetryService = .shared) {
        service.track("shared_agent_added")
    }

    // MARK: - Derivation helpers

    /// Whether a chat request counts as a new top-level message for the
    /// `message_sent` KPI. True only when the request's last message is a
    /// `user` turn. Tool-loop continuations (agent-run server loop, Chat UI
    /// tool loop, plugin loops) re-enter with a trailing `tool`/`assistant`
    /// message and so return `false`, which is what keeps a multi-step answer
    /// from counting as multiple messages. Inspects only the role enum —
    /// never message content.
    nonisolated static func isPrimaryUserTurn(_ messages: [ChatMessage]) -> Bool {
        messages.last?.role == "user"
    }

    /// Stable, snake_case token for the inference surface. Decoupled from
    /// `RequestSource.rawValue` (which is display copy like `"Chat UI"`) so
    /// the analytics value never shifts if that display string is localized
    /// or reworded.
    nonisolated static func sourceToken(_ source: InferenceSource) -> String {
        switch source {
        case .chatUI: return "chat_ui"
        case .evaluation: return "evaluation"
        case .agent: return "agent"
        case .httpAPI: return "http_api"
        case .plugin: return "plugin"
        case .p2p: return "p2p"
        case .scheduled: return "scheduled"
        case .channel: return "channel"
        case .schedule: return "schedule"
        case .watcher: return "watcher"
        case .webhook: return "webhook"
        case .email: return "email"
        case .automation: return "automation"
        case .selfSchedule: return "self_schedule"
        case .tool: return "tool"
        case .system: return "system"
        }
    }

    /// The `message_sent` `source` token. Internal model calls that ride a
    /// chat-owned engine (workflow steps, delegated subagents) and turns this
    /// Mac hosts for another of the user's devices would otherwise report as
    /// `chat_ui` and inflate the headline chat count, so they get their own
    /// tokens. A workflow step wins over subagent: agentic nodes are both.
    nonisolated static func messageSourceToken(
        base: InferenceSource,
        inWorkflow: Bool,
        isSubagent: Bool,
        forSyncedDevice: Bool
    ) -> String {
        if inWorkflow { return "workflow" }
        if isSubagent { return "subagent" }
        if forSyncedDevice { return "synced_device" }
        return sourceToken(base)
    }

    /// What the request asked the resolved local model to do, classified by
    /// model TYPE, not name: the bundle's config.json (`model_type` /
    /// `architectures`, via `EmbeddingDetection`) decides whether this is an
    /// encoder-only embedding model. A name denylist here would reopen with
    /// every new embedding model (`potion-base-32m`, lowercase variants, …);
    /// the config check classifies future models structurally. Unresolvable
    /// ids stay `chat` — the classifier never hides generative traffic.
    nonisolated static func localModelCapability(
        _ modelId: String,
        resolveBundleDirectory: (String) -> URL? = defaultBundleDirectoryResolver
    ) -> String {
        guard let directory = resolveBundleDirectory(modelId) else { return "chat" }
        return EmbeddingDetection.isEmbedding(at: directory) ? "embedding" : "chat"
    }

    /// Model-id → on-disk bundle directory, delegating to the single source
    /// of truth (`findInstalledMLXModel` accepts short and `ORG/REPO` forms,
    /// case-insensitive). Same main-thread guard as
    /// `LocalReasoningCapability`: the blocking lookup can park on the
    /// cold-cache launch scan, but `messageInfo` runs on the `ChatEngine`
    /// actor, so production always takes the authoritative branch.
    nonisolated private static let defaultBundleDirectoryResolver: @Sendable (String) -> URL? = { modelId in
        let cacheOnly = Thread.isMainThread && !RuntimeEnvironment.isUnderTests
        let found =
            cacheOnly
            ? ModelManager.findInstalledMLXModelFromCache(named: modelId)
            : ModelManager.findInstalledMLXModel(named: modelId)
        return found?.localDirectory
    }

    /// Derive the privacy-reviewed `message_sent` dimensions from a resolved
    /// route. `nonisolated` so the `ChatEngine` actor can call it directly;
    /// it only reads `Sendable`, nonisolated state (`RemoteProviderService`'s
    /// immutable `provider`).
    nonisolated static func messageInfo(
        service: ModelService,
        effectiveModel: String,
        source: InferenceSource,
        isAgent: Bool,
        stream: Bool,
        inWorkflow: Bool = false,
        isSubagent: Bool = false,
        forSyncedDevice: Bool = false,
        defaults: UserDefaults = .standard
    ) -> MessageTelemetryInfo {
        let modelSource: String
        let model: String?
        let providerType: String
        let modelHash: String?
        let capability: String

        if let remote = service as? RemoteProviderService {
            // User-configured remote: omit the (possibly identifying) model
            // id, keep the closed-enum provider type, and hash the id so
            // distinct custom models stay countable.
            modelSource = "remote"
            model = nil
            providerType = remote.provider.providerType.rawValue
            modelHash = TelemetryService.anonymizedRemoteId(effectiveModel)
            capability = "chat"
        } else if service.id == FoundationModelService.serviceId {
            modelSource = "foundation"
            model = effectiveModel
            providerType = "foundation"
            modelHash = nil
            capability = "chat"
        } else {
            // Local MLX catalog model — id is curated and safe to send.
            // Local discovery also includes embedding bundles (HF cache, LM
            // Studio imports) that clients can still point chat requests at;
            // classify by model type so the headline chat KPI can exclude
            // them structurally.
            modelSource = "local"
            model = effectiveModel
            providerType = "mlx"
            modelHash = nil
            capability = localModelCapability(effectiveModel)
        }

        let token = messageSourceToken(
            base: source, inWorkflow: inWorkflow, isSubagent: isSubagent, forSyncedDevice: forSyncedDevice)

        // Attach the onboarding brain choice only to chat-UI sends — it's a
        // funnel join for "did the user who picked path X send a message", and
        // it would be misleading on HTTP-API / plugin / workflow traffic. The
        // fallback keeps the dimension total: after the `none`/`pre_choice`
        // writers, `unknown` should be unreachable, but omission would
        // silently reopen the coverage gap this vocabulary exists to close.
        let brainSource =
            token == "chat_ui" ? (persistedBrainSource(defaults: defaults) ?? brainSourceUnknown) : nil

        return MessageTelemetryInfo(
            source: token,
            modelSource: modelSource,
            model: model,
            providerType: providerType,
            modelHash: modelHash,
            isAgent: isAgent,
            stream: stream,
            brainSource: brainSource,
            capability: capability
        )
    }
}
