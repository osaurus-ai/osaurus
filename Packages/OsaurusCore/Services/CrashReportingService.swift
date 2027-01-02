//
//  CrashReportingService.swift
//  osaurus
//
//  Crash + app-hang reporting via the Sentry Cocoa SDK. Wraps the SDK so the
//  rest of the app never imports Sentry directly and every lifecycle decision
//  flows through one gate.
//
//  Consent is independent from usage analytics (`TelemetryService`). Crash
//  reporting is *opt-out*: enabled by default and active from launch unless the
//  user has explicitly turned it off (onboarding, the existing-user prompt, or
//  Settings → Privacy). Crashes carry no PII (see `startSentry`), so defaulting
//  on maximises the signal that actually helps fix what breaks; analytics, by
//  contrast, stays opt-in.
//

import Foundation
import MLX
import MLXLMCommon
import Sentry
import os

@MainActor
public final class CrashReportingService {
    public static let shared = CrashReportingService()

    /// Sentry environment, decided at compile time, mirroring
    /// `TelemetryService`'s tracking mode: DEBUG crashes land in a `debug`
    /// environment so local testing never pollutes the production issue
    /// stream, Release reports as `production`.
    #if DEBUG
        private static let environment = "debug"
    #else
        private static let environment = "production"
    #endif

    /// `UserDefaults` flag the consent UI toggles. Crash reporting is opt-out,
    /// so the key is read as "enabled unless explicitly false": absent (a fresh
    /// install or a user who never touched it) = on; `false` = the user turned
    /// it off.
    private static let consentKey = "crashReportingEnabled"

    /// Whether `SentrySDK.start` has been called this process. Guards against
    /// double-starts and lets `setEnabled(false)` know there's something to
    /// tear down.
    private var started = false
    public var isStarted: Bool { started }

    // MARK: - Testing seam

    /// Where the consent decision is persisted. Injectable so unit tests can
    /// use an isolated suite instead of polluting `.standard`.
    private let defaults: UserDefaults

    /// Resolves the Sentry DSN. Production reads it from the build config /
    /// Info.plist; tests inject a value (or nil to simulate a keyless build).
    private let resolveDSN: @MainActor () -> String?

    /// Boots the SDK with the resolved DSN + environment. Production wires the
    /// real Sentry start; tests inject a capture closure so the consent +
    /// lifecycle behaviour can be verified without the SDK (and without a DSN).
    private let startSDK: @MainActor (_ dsn: String, _ environment: String) -> Void

    /// Tears the SDK down. Production calls `SentrySDK.close()`; tests record it.
    private let closeSDK: @MainActor () -> Void

    /// Default init wires everything to production (consent persisted in
    /// `.standard`, DSN from Info.plist, start/close to the Sentry SDK);
    /// `shared` uses it. The parameters exist purely as a testing seam —
    /// `init` is `internal`, so the app (which links OsaurusCore as a product)
    /// still can't construct its own instance.
    init(
        defaults: UserDefaults = .standard,
        resolveDSN: @escaping @MainActor () -> String? = CrashReportingService.resolveDSNFromConfig,
        startSDK: @escaping @MainActor (_ dsn: String, _ environment: String) -> Void =
            CrashReportingService.startSentry,
        closeSDK: @escaping @MainActor () -> Void = { SentrySDK.close() }
    ) {
        self.defaults = defaults
        self.resolveDSN = resolveDSN
        self.startSDK = startSDK
        self.closeSDK = closeSDK
    }

    // MARK: - Consent

    /// Whether crash reporting is enabled. Opt-out: true unless the user has
    /// explicitly turned it off, so a fresh install (absent key) reports on.
    public var isEnabled: Bool {
        if let enabledOverride { return enabledOverride }
        return defaults.object(forKey: Self.consentKey) as? Bool ?? true
    }

    /// Consent value written this process, authoritative over `defaults`.
    ///
    /// `setEnabled` blocked the main thread here: writing the key goes through
    /// cfprefsd over XPC, and a busy prefs daemon stalls the caller for seconds
    /// while the toggle sits mid-layout. The write is now deferred to
    /// `writeQueue`, so the value has to stay in memory as well: `isEnabled`
    /// and `startIfConsented()` read it back immediately after `setEnabled`,
    /// and a `defaults` read racing the queued write would see the old value.
    /// The cache cannot go stale because `setEnabled` is the only writer of
    /// the key and it updates both sides.
    private var enabledOverride: Bool?

    /// Serial queue owning the consent write, so two rapid toggles land in the
    /// order they were made and the last one also wins in `defaults`.
    private let writeQueue = DispatchQueue(
        label: "com.dinoki.osaurus.crash-consent-write")

    /// Blocks until any queued consent write has reached `defaults`. Tests and
    /// shutdown paths use this to observe the persisted value.
    public func flushPendingWrites() {
        writeQueue.sync {}
    }

    // MARK: - Lifecycle

    /// Start crash reporting iff it's enabled and a DSN is configured. Call
    /// once from `applicationDidFinishLaunching`, as early as possible so the
    /// crash handler is installed before risky startup work.
    ///
    /// Idempotent, and a silent no-op when crash reporting is disabled or no DSN
    /// is configured — so contributor builds without a DSN never phone home.
    /// Because reporting is opt-out (enabled by default), this boots Sentry on
    /// the very first launch, so even first-run crashes are captured unless the
    /// user has turned it off.
    public func startIfConsented() {
        guard !started else { return }
        guard isEnabled else { return }
        guard let dsn = resolveDSN(), !dsn.isEmpty else { return }
        startSDK(dsn, Self.environment)
        started = true
    }

    /// Record the consent decision and act on it. Persists the choice, then
    /// starts the SDK if enabled (the crash handler becomes active immediately,
    /// covering the rest of this session) or closes it if disabled so nothing
    /// further is sent. Called from the onboarding consent step and
    /// Settings → Privacy.
    public func setEnabled(_ enabled: Bool) {
        enabledOverride = enabled
        let defaults = self.defaults
        let key = Self.consentKey
        writeQueue.async { defaults.set(enabled, forKey: key) }
        if enabled {
            startIfConsented()
        } else {
            guard started else { return }
            closeSDK()
            started = false
        }
    }

    // MARK: - Runtime telemetry

    /// Run `body` with Sentry's app-hang watchdog paused.
    ///
    /// Use for work that is *expected* to block the main thread for a while — e.g. a
    /// synchronous accessibility/automation plugin call that drives another app and waits on
    /// it — so a legitimately long operation isn't reported as a false-positive app hang.
    /// Other main-thread hangs stay covered. A no-op (just runs `body`) when crash reporting
    /// isn't running.
    public func withAppHangTrackingPaused<T>(_ body: () throws -> T) rethrows -> T {
        guard started else { return try body() }
        SentrySDK.pauseAppHangTracking()
        defer { SentrySDK.resumeAppHangTracking() }
        return try body()
    }

    /// Record a breadcrumb on the active Sentry scope so the next captured event (e.g. an app
    /// hang) shows what was happening. Pass identifiers only — never user content or PII.
    ///
    /// `static` and `nonisolated` so hot, off-main paths (such as plugin tool invocation) can
    /// annotate without hopping to the main actor, which can deadlock when the main thread is
    /// busy. A no-op when crash reporting isn't running (Sentry drops breadcrumbs with no SDK).
    ///
    /// Each breadcrumb is also mirrored as a structured Sentry Log row. Breadcrumbs only
    /// travel attached to a captured event, so a release with few events has almost no
    /// queryable timeline — the 0.22.6 triage had zero Logs rows to correlate hangs against.
    /// The mirror gives release triage a searchable stream (same category/message contract:
    /// identifiers only) without instrumenting every call site twice.
    public nonisolated static func recordBreadcrumb(category: String, message: String) {
        guard SentrySDK.isEnabled else { return }
        // Serialize/record off the caller's thread: `addBreadcrumb` serializes
        // the crumb (including an ICU date-format of its timestamp), which has
        // stalled the main thread for seconds under memory pressure. The
        // serial queue preserves breadcrumb ordering; the timestamp is stamped
        // at `Breadcrumb` init inside the block, a few ms after the call.
        breadcrumbQueue.async {
            let crumb = Breadcrumb(level: .info, category: category)
            crumb.message = message
            SentrySDK.addBreadcrumb(crumb)
            SentrySDK.logger.info(message, attributes: ["category": category])
        }
    }

    private nonisolated static let breadcrumbQueue = DispatchQueue(
        label: "com.dinoki.osaurus.crash-breadcrumbs", qos: .utility)

    /// Handled eval failures do not produce a fatal crash event. Record the
    /// known interactivity signature without the raw error, prompt or output.
    /// Limits and occupancy are sampled when terminal info arrives. Producer
    /// drain may still be in progress; this is neither peak nor at-fault policy.
    nonisolated static func recordHandledGPUFailure(
        _ failure: GenerationFailure, modelName: String, promptTokens: Int, generatedTokens: Int,
        context: HandledGPUFailureContext = HandledGPUFailureContext()
    ) {
        guard SentrySDK.isEnabled,
            let report = HandledGPUFailureReport(failure: failure, modelName: modelName,
                promptTokens: promptTokens, generatedTokens: generatedTokens, context: context)
        else { return }
        let saved = ServerRuntimeSettingsStore.snapshot().memorySafety
        let status = MemoryStatus.snapshot()
        let allocator = MLX.Memory.snapshot()
        var observed: [String: Any] = [
            "scope": "process_wide_not_request_peak",
            "observed_at_unix_seconds": Date().timeIntervalSince1970,
            "memory_limit_bytes": status.memoryLimit,
            "allocator_cache_limit_bytes": status.cacheLimit,
            "physical_memory_bytes": status.physicalMemory,
            "rss_bytes": status.currentRSS,
            "mlx_active_bytes": allocator.activeMemory,
            "mlx_cached_bytes": allocator.cacheMemory,
            "host_memory_pressure": SubagentMemoryPressure.sampled().rawValue,
            "gpu_architecture": MLX.GPU.deviceInfo().architecture,
        ]
        if let footprint = ProcessMemoryProbe.currentPhysFootprintMB() {
            observed["phys_footprint_bytes"] = UInt64(footprint * 1024 * 1024)
        }
        let savedProfile = HandledGPUFailureReport.savedProfileContext(saved)
        // Serialize before crossing the queue: [String: Any] is not Sendable.
        // All values are the numeric/identifier allowlist constructed above.
        guard let data = try? JSONSerialization.data(withJSONObject: [
            "saved_profile": savedProfile, "observed_at_terminal_info": observed,
        ]) else { return }
        breadcrumbQueue.async {
            // Consent can be revoked while a report is queued.
            guard SentrySDK.isEnabled,
                let memory = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            SentrySDK.capture(event: makeHandledGPUFailureEvent(report: report, memory: memory))
        }
    }

    nonisolated static func makeHandledGPUFailureEvent(
        report: HandledGPUFailureReport, memory: [String: Any]
    ) -> Event {
        let event = Event(level: .error)
        event.message = SentryMessage(formatted: "Handled Metal GPU failure: Impacting Interactivity")
        event.fingerprint = ["handled-metal-gpu-failure", "impacting-interactivity"]
        event.tags = ["gpu.failure": "impacting_interactivity", "gpu.stage": report.stage]
        event.context = ["gpu_generation_failure": report.context, "gpu_memory_snapshot": memory]
        return event
    }

    // MARK: - Sync store problems

    /// Why the chat list can come up empty while every other store is fine.
    enum SyncStoreProblem: Equatable, Sendable {
        /// The sync store didn't open; `code` is the `SyncErrorCode`, nil for
        /// an error that isn't a `SyncError`.
        case openFailed(code: UInt32?, afterNewerBuild: Bool)
        /// The update of the store's format stopped at `step` with the error `cause`. `restored`: it is as it was.
        case updateFailed(step: String, cause: UInt32, restored: Bool)
        /// Databases of chats set aside to wait for a recovery phrase.
        case setAside(count: Int)

        var reportKey: String {
            switch self {
            case let .openFailed(code, _): "open-failed-\(code.map(String.init) ?? "other")"
            case let .updateFailed(step, cause, restored): "update-failed-\(step)-\(cause)-\(restored)"
            case .setAside: "set-aside"
            }
        }
    }

    /// Reports `problem` once per launch for each kind and error code: a
    /// failed open retries and the status model refreshes every few seconds.
    /// Error codes and counts only, never paths, messages or account details.
    nonisolated static func recordSyncStoreProblem(_ problem: SyncStoreProblem) {
        guard SentrySDK.isEnabled else { return }
        let isNew = reportedSyncStoreProblems.withLock { $0.insert(problem.reportKey).inserted }
        guard isNew else { return }
        breadcrumbQueue.async {
            guard SentrySDK.isEnabled else { return }
            SentrySDK.capture(event: makeSyncStoreProblemEvent(problem))
        }
    }

    private nonisolated static let reportedSyncStoreProblems = OSAllocatedUnfairLock(initialState: Set<String>())

    nonisolated static func makeSyncStoreProblemEvent(_ problem: SyncStoreProblem) -> Event {
        switch problem {
        case let .openFailed(code, afterNewerBuild):
            let codeTag = code.map(String.init) ?? "other"
            let event = Event(level: .error)
            event.message = SentryMessage(formatted: "Sync store failed to open: code \(codeTag)")
            event.fingerprint = ["sync-store-problem", "open-failed", codeTag]
            event.tags = [
                "sync.problem": "open_failed",
                "sync.error_code": codeTag,
                "sync.after_newer_build": afterNewerBuild ? "yes" : "no",
            ]
            return event
        case let .updateFailed(step, cause, restored):
            let event = Event(level: .error)
            event.message = SentryMessage(formatted: "Sync store update failed: \(step), code \(cause)")
            event.fingerprint = ["sync-store-problem", "update-failed", step, String(cause)]
            event.tags = [
                "sync.problem": "update_failed",
                "sync.update_step": step,
                "sync.error_code": String(cause),
                "sync.update_restored": restored ? "yes" : "no",
            ]
            return event
        case let .setAside(count):
            let event = Event(level: .warning)
            event.message = SentryMessage(formatted: "Sync databases set aside for a recovery phrase")
            event.fingerprint = ["sync-store-problem", "set-aside"]
            event.tags = ["sync.problem": "set_aside"]
            event.context = ["sync_set_aside": ["databases": count]]
            return event
        }
    }

    // MARK: - Main-thread stall reporting

    /// Privacy-safe description of one operation in flight during a stall
    /// (identifiers only — never content, paths, or account names).
    public struct StallOperation: Sendable {
        public let subsystem: String
        public let operation: String
        public let ageSeconds: TimeInterval

        public init(subsystem: String, operation: String, ageSeconds: TimeInterval) {
            self.subsystem = subsystem
            self.operation = operation
            self.ageSeconds = ageSeconds
        }
    }

    /// Report a `MainThreadWatchdog` breach to Sentry as a first-class event.
    ///
    /// The event is fingerprinted on the longest-running instrumented
    /// operation, so a Keychain stall, a database stall, and an AX stall
    /// become separate, individually-actionable issue groups instead of
    /// collapsing into one omnibus "app hang" bucket. The watchdog throttles
    /// calls (one per stall episode, minimum interval between reports);
    /// this method assumes that and always records.
    ///
    /// `static`/`nonisolated`: called from the watchdog's background queue
    /// while the main thread is — by definition — blocked. Must never hop
    /// to the main actor.
    public nonisolated static func recordMainThreadStall(
        thresholdSeconds: TimeInterval,
        operations: [StallOperation]
    ) {
        guard SentrySDK.isEnabled else { return }
        breadcrumbQueue.async {
            let primary = operations.max(by: { $0.ageSeconds < $1.ageSeconds })
            let opsSummary =
                operations.isEmpty
                ? "none"
                : operations
                    .map { "\($0.subsystem).\($0.operation)(\(Int($0.ageSeconds))s)" }
                    .joined(separator: ",")

            let event = Event(level: .warning)
            event.message = SentryMessage(
                formatted:
                    "Main thread blocked >\(Int(thresholdSeconds))s — \(primary.map { "\($0.subsystem).\($0.operation)" } ?? "uninstrumented")"
            )
            // Stable, operation-based grouping. Uninstrumented stalls share
            // one group ("uninstrumented") — a signal that ledger coverage
            // is missing where users actually hang.
            event.fingerprint = [
                "main-thread-stall",
                primary?.subsystem ?? "uninstrumented",
                primary?.operation ?? "unknown",
            ]
            // Machine-condition tags so the (deliberately coarse)
            // "uninstrumented" group can still be segmented in Sentry:
            // production data (APPLE-MACOS-1BV) shows these stalls cluster
            // on memory-starved / low-power machines, and tags — unlike the
            // SDK's device context — are filterable and aggregatable.
            let thermal: String
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: thermal = "nominal"
            case .fair: thermal = "fair"
            case .serious: thermal = "serious"
            case .critical: thermal = "critical"
            @unknown default: thermal = "unknown"
            }
            let availableMemory = currentAvailableMemoryBytes()

            event.tags = [
                "stall.subsystem": primary?.subsystem ?? "uninstrumented",
                "stall.operation": primary?.operation ?? "unknown",
                "stall.available_memory": availableMemory.map(availableMemoryBucket) ?? "unknown",
                "stall.low_power": ProcessInfo.processInfo.isLowPowerModeEnabled ? "yes" : "no",
                "stall.thermal": thermal,
            ]
            var stallContext: [String: Any] = [
                "threshold_seconds": thresholdSeconds,
                "operations": opsSummary,
            ]
            if let availableMemory {
                stallContext["available_memory_bytes"] = availableMemory
            }
            event.context = ["main_thread_stall": stallContext]
            SentrySDK.capture(event: event)
        }
    }

    /// Reclaimable-now memory (free + inactive pages), the closest cheap
    /// proxy for "how much headroom did this machine have when the main
    /// thread stalled". Called off the main thread (the main thread is, by
    /// definition, blocked).
    private nonisolated static func currentAvailableMemoryBytes() -> UInt64? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pageSize = UInt64(getpagesize())
        return (UInt64(stats.free_count) + UInt64(stats.inactive_count)) &* pageSize
    }

    /// Coarse buckets keep the tag's cardinality Sentry-friendly while still
    /// separating "genuinely starved" from "plenty of headroom".
    private nonisolated static func availableMemoryBucket(_ bytes: UInt64) -> String {
        switch bytes {
        case ..<(512 << 20): return "<512MB"
        case ..<(1 << 30): return "512MB-1GB"
        case ..<(2 << 30): return "1-2GB"
        case ..<(4 << 30): return "2-4GB"
        default: return ">=4GB"
        }
    }

    // MARK: - DSN resolution

    /// Key precedence mirrors `TelemetryService.resolveAppKey()`:
    ///   1. (DEBUG only) `SENTRY_DSN` environment variable — optional override
    ///      for one-off local runs; never committed.
    ///   2. `SentryDSN` in Info.plist, populated by the `$(SENTRY_DSN)` build
    ///      setting. In DEBUG that comes from the gitignored
    ///      `App/osaurus/Secrets.xcconfig`; in Release it's injected by CI.
    /// The env-var path is compiled out of Release builds. Returns nil when no
    /// DSN is found so crash reporting stays disabled.
    private static func resolveDSNFromConfig() -> String? {
        #if DEBUG
            if let env = ProcessInfo.processInfo.environment["SENTRY_DSN"],
                !env.isEmpty
            {
                return env
            }
        #endif
        if let plist = Bundle.main.object(forInfoDictionaryKey: "SentryDSN") as? String,
            !plist.isEmpty
        {
            #if DEBUG
                // Common footgun: an `.xcconfig` treats `//` as a comment, so a
                // raw `https://…@…/…` DSN gets truncated to `https:` — non-empty
                // (so it passes the gate) but unparseable, and Sentry silently
                // disables itself. Flag it loudly rather than failing quietly.
                if !plist.contains("://") {
                    NSLog(
                        "[Osaurus] SENTRY_DSN looks truncated (\"%@\"). An xcconfig treats "
                            + "// as a comment — escape the scheme slashes in Secrets.xcconfig "
                            + "(e.g. SLASH = / then https:$(SLASH)$(SLASH)…).",
                        plist
                    )
                }
            #endif
            return plist
        }
        return nil
    }

    // MARK: - SDK configuration

    /// The production `SentrySDK.start`. Deliberately lean and privacy-first:
    /// crash reporting and app-hang tracking only — no tracing, profiling,
    /// metrics, screenshots, view hierarchy, or PII.
    private static func startSentry(dsn: String, environment: String) {
        SentrySDK.start { options in
            options.dsn = dsn
            options.environment = environment
            // releaseName defaults to "<bundle id>@<version>+<build>".

            // Scope: crashes + app hangs. Watchdog termination is not
            // available on macOS; everything performance-related is off.
            options.enableCrashHandler = true
            // Off by default on macOS. Without it, an uncaught NSException
            // (e.g. AppKit throwing mid-layout) reaches
            // `+[NSApplication _crashOnException:]` and is reported only as a
            // bare EXC_BREAKPOINT trap with the exception name and reason lost
            // (APPLE-MACOS-EF).
            options.enableUncaughtNSExceptionReporting = true
            options.enableAppHangTracking = true
            // The SDK's 2s default fires on transient, non-fully-blocking
            // stalls — a few dropped frames during heavy SwiftUI updates or
            // model metadata loads — which dominate the issue stream as
            // low-actionability noise (the captured stack is just wherever the
            // main thread was sampled, not a real blocking call). On iOS the
            // SDK can split fully- from non-fully-blocking hangs and drop the
            // latter via `enableReportNonFullyBlockingAppHangs`, but that
            // differentiation does not exist on macOS. Raising the threshold is
            // the macOS-equivalent lever: 3s still catches genuine multi-second
            // freezes while filtering out the brief churn.
            options.appHangTimeoutInterval = 3.0
            options.enableWatchdogTerminationTracking = false
            options.enableAutoPerformanceTracing = false
            options.tracesSampleRate = 0.0

            // Release health: sessions are what turn raw event counts into
            // "N of M users affected" and crash-free rates per release. On by
            // default in the SDK, but pinned explicitly because triage depends
            // on it — 0.22.6 had to be triaged from bare event counts.
            options.enableAutoSessionTracking = true

            // Structured logs (mirrored from `recordBreadcrumb`): gives each
            // release a queryable operation timeline in Sentry → Logs. Same
            // privacy contract as breadcrumbs — identifiers only, no content.
            options.enableLogs = true

            // Don't turn transient network failures into issues, and don't log
            // outgoing request URLs as breadcrumbs — both are on by default,
            // both are out of scope (a failed HTTP response isn't a crash), and
            // the URLs would reveal which endpoints/providers the app talks to.
            options.enableCaptureFailedRequests = false
            options.enableNetworkBreadcrumbs = false

            // Privacy. Never attach identity or the device hostname — consistent
            // with the consent prompt's "nothing is tied to you" promise.
            // (Screenshot / view-hierarchy attachment are iOS/tvOS-only options
            // and don't exist on the macOS SDK, so there's nothing to disable.)
            options.sendDefaultPii = false
            options.beforeSend = { event in
                // Defense-in-depth on top of `sendDefaultPii = false`: strip
                // the device hostname (often "<Name>'s MacBook") and every
                // identifying user field from the event before it leaves the
                // machine. Keep ONLY the SDK's anonymous installation id — a
                // random UUID stored locally, attached by the SDK as `user.id`
                // when no user is set. Blanking the whole user (as 0.22.6 did)
                // made Sentry report "Users Impacted: 0" on every issue, so
                // release triage couldn't tell one broken machine from a fleet.
                let anonymous = User()
                anonymous.userId = event.user?.userId
                event.user = anonymous
                event.serverName = nil
                annotateAppHangEvent(event)
                return event
            }

            #if DEBUG
                options.debug = true
            #endif
        }
    }

    /// Enrich the SDK's own AppHang events with the operation the
    /// `MainThreadOperationLedger` says was in flight when the hang fired.
    ///
    /// Without this, every hang groups purely by sampled stack — and since a
    /// blocked main thread is usually sampled somewhere inside AppKit/SwiftUI
    /// plumbing rather than at the blocking call, unrelated hangs collapsed
    /// into one un-actionable omnibus issue (APPLE-MACOS-5, 13k events). With
    /// an instrumented operation active, the event is re-fingerprinted on
    /// `subsystem.operation`, splitting Keychain stalls from database stalls
    /// from AX stalls into individually-triageable groups. Hangs with no
    /// instrumented operation keep the SDK's default stack grouping (there is
    /// nothing better to group on — and their volume tells us where ledger
    /// coverage is still missing).
    ///
    /// `nonisolated`: `beforeSend` runs on the SDK's ANR-monitor thread while
    /// the main thread is blocked; the ledger is lock-protected and safe.
    private nonisolated static func annotateAppHangEvent(_ event: Event) {
        let isAppHang =
            event.exceptions?.contains { $0.type?.hasPrefix("App Hang") == true } ?? false
        guard isAppHang else { return }

        let operations = MainThreadOperationLedger.shared.snapshot()
        guard let primary = operations.first else {
            event.tags = (event.tags ?? [:]).merging(
                ["stall.subsystem": "uninstrumented"], uniquingKeysWith: { _, new in new }
            )
            return
        }
        event.tags = (event.tags ?? [:]).merging(
            [
                "stall.subsystem": primary.subsystem,
                "stall.operation": primary.operation,
            ],
            uniquingKeysWith: { _, new in new }
        )
        event.fingerprint = ["app-hang", primary.subsystem, primary.operation]
    }
}
