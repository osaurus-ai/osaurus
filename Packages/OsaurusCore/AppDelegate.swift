//
//  AppDelegate.swift
//  osaurus
//
//  Created by Terence on 8/17/25.
//

import AVFoundation
import AppKit
import Combine
import CoreServices
import OsaurusRepository
import QuartzCore
import SwiftUI
import os.log

/// File-scope logger for the AppDelegate surface. Matches the
/// `ai.osaurus` subsystem used elsewhere in OsaurusCore so the
/// whole app can be filtered with one `log stream --subsystem ai.osaurus`.
private let log = Logger(subsystem: "ai.osaurus", category: "AppDelegate")

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    public static weak var shared: AppDelegate?
    let serverController = ServerController()
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    /// Global mouse-down monitor that dismisses the status popover when the
    /// user clicks in another app or on the desktop. `.transient` only covers
    /// clicks inside our own windows, so this fills the gap for outside clicks.
    private var popoverDismissMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []
    /// Set when a silent (login-item/CLI) launch skipped the telemetry consent
    /// prompt; consumed on the next foreground activation, which is the first
    /// moment there is a window to host the alert.
    private var telemetryConsentDeferredToActivation = false
    let updater = UpdaterViewModel()

    private var activityDot: NSView?
    private var vadDot: NSView?
    private var pendingPopoverAction: (@MainActor () -> Void)?
    private var shouldLoadPluginsAfterFirstServerStart = false
    private var hasCompletedFirstServerStartWork = false
    private var launchEmbeddingInitTask: Task<Void, Never>?
    private var keychainDisabledTestMode: Bool {
        StorageKeyManager.disablesKeychainForProcess
    }
    private var keychainDisabledUIPresentationMode: Bool {
        ProcessInfo.processInfo.environment["OSAURUS_KEYCHAIN_FREE_SHOW_UI"] == "1"
    }
    /// Live sandbox proofs need the registrar (auto-start, sandbox tools in
    /// chat) without the login Keychain; headless proofs keep skipping it.
    private var keychainDisabledSandboxMode: Bool {
        ProcessInfo.processInfo.environment["OSAURUS_KEYCHAIN_FREE_SANDBOX"] == "1"
    }

    /// Runs before AppKit shows its first window. Anything that influences
    /// window painting on launch (activation policy, automatic-termination
    /// hold, restoration opt-outs, the SwiftUI Settings-placeholder hide)
    /// must happen here, not in `applicationDidFinishLaunching` — otherwise
    /// AppKit gets one or more frames where a stale/auto-presented window
    /// can flash before our real window is up.
    public func applicationWillFinishLaunching(_ notification: Notification) {
        // First, so the launch itself lands in tmp/osaurus.log (debug only).
        ConsoleLogFile.start()
        // The sync core's own records (sessions, admission), into the same log.
        SyncCoreLog.start()
        #if DEBUG
            // Per-token label trace for the OpenAI privacy model, into the same
            // log: shows whether the model predicts nothing or the decoder drops
            // it. Prints the first 80 chars of each scanned segment, so debug
            // only; set OSAURUS_PRIVACY_TRACE=0 in the scheme to silence it.
            PrivacyFilterKitDiagnostics.traceInference =
                ProcessInfo.processInfo.environment["OSAURUS_PRIVACY_TRACE"] != "0"
        #endif
        UncaughtExceptionLogger.install()

        AppDelegate.shared = self

        // Pin the process against macOS automatic termination. We're an
        // `LSUIElement=YES` agent (no Dock window) that exposes a local HTTP
        // server, so the AppKit defaults can decide we're "idle" once the
        // chat overlay closes and quietly suspend or kill us — which on a
        // 2026-05-07 repro silently terminated the app mid-Ling decode after
        // ~12 minutes of UI idleness, surfacing in the chat UI as
        // "greeting → freeze → end" (the streamed connection drops with the
        // process). The reason string is held for app lifetime; we never
        // re-enable, since the inference path is always potentially active.
        ProcessInfo.processInfo.disableAutomaticTermination(
            "Osaurus local LLM HTTP server (long-running)"
        )

        // Tahoe only early launch hygiene. Sequoia reported launch
        // failures with this block active, so it falls back to the
        // sequencing in `applicationDidFinishLaunching`
        if #available(macOS 26.0, *) {
            // Finalise the activation policy before AppKit paints its first
            // frame. `LSUIElement=YES` in Info.plist means we launch as
            // `.accessory`. if the user wants a Dock icon we have to flip to
            // `.regular` *before* SwiftUI / AppKit can auto-present any window
            // (e.g. the `Settings { EmptyView() }` placeholder) or that flip
            // surfaces as a one-frame flash of an unrelated window.
            let hideDockIcon = ServerConfigurationStore.load()?.hideDockIcon ?? false
            NSApp.setActivationPolicy(hideDockIcon ? .accessory : .regular)

            // close (and watch for re-presents of) the SwiftUI managed
            // `Settings { EmptyView() }` placeholder window. our real settings
            // surface is `ManagementView` opened via `showManagementWindow`;
            // the placeholder only exists to anchor `.commands`
            suppressSwiftUISettingsPlaceholder()

            // opt out of AppKit snapshot state restoration. window positions
            // still autosave via `setFrameAutosaveName`. what we're killing is
            // the launch time blit of the previous run's window snapshots
            disableAppKitStateRestoration()
        }
    }

    public func applicationSupportsSecureRestorableState(
        _ app: NSApplication
    ) -> Bool {
        // Paired with `disableAppKitStateRestoration()`. Sequoia keeps
        // AppKit's default restore behavior
        if #available(macOS 26.0, *) { return true }
        return false
    }

    private func disableAppKitStateRestoration() {
        UserDefaults.standard.register(defaults: [
            "NSQuitAlwaysKeepsWindows": false
        ])
    }

    /// Hide SwiftUI's `Settings { EmptyView() }` placeholder window so it
    /// can't paint for a frame before our onboarding window appears. We
    /// observe both key and occlusion-state changes because the window
    /// can be ordered on-screen without becoming key (background launch
    /// or another app frontmost). The deferred-Task sweep is the
    /// belt-and-suspenders for the case where neither notification fires
    /// before SwiftUI paints.
    private static let swiftUISettingsPlaceholderID = "com_apple_SwiftUI_Settings_window"

    private static let swiftUISettingsPlaceholderNotifications: [Notification.Name] = [
        NSWindow.didBecomeKeyNotification,
        NSWindow.didChangeOcclusionStateNotification,
    ]

    private func suppressSwiftUISettingsPlaceholder() {
        sweepSwiftUISettingsPlaceholder()
        for name in Self.swiftUISettingsPlaceholderNotifications {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleSwiftUIPlaceholderEvent(_:)),
                name: name,
                object: nil
            )
        }
    }

    private func sweepSwiftUISettingsPlaceholder() {
        for window in NSApp.windows
        where window.identifier?.rawValue == Self.swiftUISettingsPlaceholderID {
            hidePlaceholder(window)
        }
    }

    @objc private func handleSwiftUIPlaceholderEvent(_ note: Notification) {
        guard
            let window = note.object as? NSWindow,
            window.identifier?.rawValue == Self.swiftUISettingsPlaceholderID
        else { return }
        hidePlaceholder(window)
    }

    private func hidePlaceholder(_ window: NSWindow) {
        window.orderOut(nil)
        window.setIsVisible(false)
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Before anything reads or writes `~/.osaurus`. Exits without
        // AppKit's terminate path, whose handlers assume a finished launch.
        guard SiblingAppGuard.waitForSiblingToQuit() else { exit(0) }

        // Lift the default 256-fd soft limit before the NIO server, plugin
        // host, and storage layer start opening descriptors — SwiftNIO dies
        // fatally on `kqueue(): Too many open files` (APPLE-MACOS-19T).
        FileDescriptorLimit.raiseToMaximum()

        // Decode agent records off main so `AgentManager.shared`'s first
        // synchronous load finds them memoized.
        AgentStore.prewarmInBackground()
        // Construct the built-in tools off main so the first
        // `ToolRegistry.shared` access (plugin load, sandbox registrar, first
        // chat compose, badge poll) doesn't build them on the main thread
        // (APPLE-MACOS-3YV).
        ToolRegistry.prewarmBuiltInToolsInBackground()
        // Before any chat window exists, so the first `restoreDraft` sees them.
        ChatDraftStore.shared.restorePersisted()

        // Before any window can become key, so the Dock reopen knows which
        // window was in use last.
        WindowFocusHistory.shared.start()

        // Attribute the PREVIOUS instance's end before anything else can
        // fail: a clean quit left a marker, a crash/SIGKILL/watchdog did not.
        // The verdict lands in `last-exit-verdict.json` + a breadcrumb, so
        // the next "app restarts silently with no crash report" report is
        // attributable instead of unfalsifiable.
        let exitVerdict = TerminationForensics.evaluateAtLaunch()
        let interruptedRun = InFlightRunMarker.shared.evaluateAtLaunch(verdict: exitVerdict)

        // sequoia fallback. Tahoe already ran this in
        // `applicationWillFinishLaunching`.
        if #unavailable(macOS 26.0) {
            let hideDockIcon = ServerConfigurationStore.load()?.hideDockIcon ?? false
            NSApp.setActivationPolicy(hideDockIcon ? .accessory : .regular)
        }

        // A first-time redeem code is valid only when redemption is the
        // wallet's first signed Router action. Prepare this persisted gate
        // before any launch subsystem can attempt a signed request.
        RouterCreditAcquisitionCoordinator.shared.prepareForLaunch(
            isFreshInstall: OnboardingService.shared.isFreshInstall
        )

        // Consolidate any agent records stranded in the legacy `Personas/`
        // directory into `agents/` before the first agent load. Enabling a
        // per-agent Database (or writing a custom avatar) creates `agents/`,
        // which used to flip path resolution away from `Personas/` and make
        // those agents vanish from Settings. Idempotent + conflict-safe.
        OsaurusPaths.migrateLegacyPersonasIfNeeded()

        // Make MLX C++ errors recoverable instead of process-fatal. Must run
        // before any model load can call into MLX so the first forward pass
        // is already protected. See `MLXErrorRecovery` for the rationale and
        // the specific crash class this prevents.
        MLXErrorRecovery.installGlobalHandler()

        // INVARIANT: SSD quota and storage UI share the nonblocking volume cache.
        VolumeAvailableCapacityCache.installAsDiskCacheFreeSpaceProvider()

        // Register in-tree document format adapters before any file-ingress
        // path can run. Idempotent; safe if a future migration moves this.
        DocumentAdaptersBootstrap.registerBuiltIns()

        // Register the default-agent configure-tool domain. This is what
        // wires the declarative `osaurus_config` write into `ToolRegistry`
        // and feeds the system-prompt domain menu. Adding a new domain is
        // one new file plus one register call in
        // `ConfigurationDomainBootstrap`.
        ConfigurationDomainBootstrap.registerBuiltIns()

        // Teammates' shared agents join the Orchestrator's delegation pool as
        // rosters load (removals persist as tombstones; unshared agents are
        // pruned). Installed here rather than in the store so unit tests
        // that replay roster fixtures never write the delegation config.
        WorkspaceRosterStore.installSpawnPoolAutoJoin()
        // Own agents shared into a workspace bill that workspace's pool by
        // default (opt-out via the "Bill the workspace pool" switch). Same
        // reasoning for installing here: roster fixtures in tests must not
        // write the billing preference.
        WorkspaceRosterStore.installDefaultPoolBilling()
        // One `GET /workspaces` feeds both the chat roster and the Settings
        // Workspaces list; the Settings service never refetches on the same
        // trigger.
        WorkspaceRosterStore.installWorkspaceListSync()

        // A phone paired with the 6-digit code before this launch: take the
        // keep-awake assertion and keep agents created from now on reachable
        // over the relay (the service's init does both). Kept beside Sync, also
        // after an iPhone has joined Sync, so an iPhone still on Classic can pair;
        // the first time one joins, the migration undoes the old pairing's
        // tunnels and key. Keep-awake holds while an iPhone syncs.
        _ = MobilePairingService.shared
        SyncPhoneDevices.shared.start()
        MobileConnectMigration.start()
        // Phone chats from before they were titled by content, once. Waits for
        // the off-main store open so the list it scans is the real one and
        // `shared` isn't first created on main against an unopened store.
        Task { @MainActor in
            await ChatSessionsManager.prewarmShared()
            ChatSessionsManager.shared.retitleLegacyPhoneChats()
        }

        // Warm the GitHub API token cache off the main thread so the first
        // plugin browse/import/update doesn't pay a synchronous keychain read
        // (and so an in-app token authenticates the very first request).
        GitHubAuth.preloadInBackground()

        // Warm the memoized default-models-directory resolution off the main
        // thread. Its first access enumerates candidate folders (and can stall
        // on iCloud-synced ~/Documents); paying that on a utility queue here
        // means the first main-thread caller hits the cache.
        DispatchQueue.global(qos: .utility).async {
            _ = DirectoryPickerService.defaultModelsDirectory()
        }

        // Same for the Hugging Face token: the Models → Catalog card reads its
        // presence synchronously at view-init (on the main thread), so warm the
        // cache here rather than racing that read from `ModelDownloadService`.
        HuggingFaceAuth.preloadInBackground()

        // The menu-only launch may never create a Chat or Models view. Start
        // the shared metadata scheduler here too; its first sweep is delayed
        // and respects the persisted opt-out. No model weights are loaded.
        _ = ModelManager.shared

        // Warm the chat-history database too: the first chat window's
        // synchronous session load otherwise pays the encrypted SQLite open
        // on the main thread during launch.
        ChatSessionStore.preloadInBackground()

        // Stamp the install's first-launch date BEFORE analytics come up so
        // the baseline `app_launched` can carry the install-cohort/age
        // retention dimensions. One-shot: fresh installs record now,
        // existing installs are back-dated from the data roots' birth times.
        FeatureTelemetry.stampFirstLaunchIfNeeded()

        // Bring up analytics early so the launch + onboarding funnel is
        // captured. No-ops silently when no Aptabase key is configured.
        var launchProps = FeatureTelemetry.installProps() ?? [:]
        // Lets the fresh-install funnel exclude onboarding runs in test Instances.
        // The property keeps the name it had when they were called Spaces.
        launchProps["space"] = InstanceRegistry.isDefaultActive ? "default" : "custom"
        TelemetryService.shared.configure(launchProps: launchProps)

        // Once-per-local-day retention signal (the cohort-retention
        // numerator/denominator). Consent-gated like every other event.
        FeatureTelemetry.dailyActive()
        if let interruptedRun {
            FeatureTelemetry.runOutcome(
                ChatRunOutcome(interrupted: interruptedRun), local: true, phase: interruptedRun.phase.rawValue)
        }

        // Attribute the `brain_source` dimension for installs that completed
        // onboarding before the choice existed: stamp `pre_choice` once so
        // their chat sends land in a named bucket instead of the historical
        // unattributable coverage gap.
        FeatureTelemetry.stampLegacyBrainSourceIfNeeded()

        // Install the crash + app-hang handler as early as possible so it
        // covers the rest of launch. Crash reporting is opt-out (on unless the
        // user turned it off, independent of analytics); no-ops only when
        // disabled or when no Sentry DSN is configured.
        CrashReportingService.shared.startIfConsented()

        // Detect repeated startup crashes and enter safe mode if needed
        LaunchGuard.checkOnLaunch()

        // Migrate legacy → vmlx runtime settings. Deferred out of
        // `ServerController.init()` so it doesn't run before the app
        // is fully launched. See `bootstrapRuntimeSettings()`.
        serverController.bootstrapRuntimeSettings()

        // Load the chat configuration cache now, at a predictable point in
        // launch, rather than lazily from whichever caller touches it first
        // (e.g. the StorageMaintenance tick ~30s later, which then stalled
        // the main thread inside the lazy initializer).
        _ = AppConfiguration.shared

        // Wire up the periodic SQLite maintenance ticker (PRAGMA
        // optimize / wal_checkpoint / VACUUM at sensible intervals).
        // Idempotent — safe even if some DBs aren't open yet, the
        // ticker only touches handles that are currently registered.
        Task.detached(priority: .background) {
            await StorageMaintenance.shared.start()
        }

        ModelShareService.shared.start()

        // DSV4 cache topology is owned by vmlx-swift. Leave
        // `DSV4_KV_MODE` unset here so the library default uses its
        // production SWA+CSA+HSA hybrid cache; explicit operator env vars
        // remain honored by vmlx for diagnostics.

        // App has launched
        NSLog("Osaurus server app launched")

        // Log per-launch adoption count for the Agent DB feature.
        // The total is across both built-in and custom agents
        // because `effectiveDBEnabled` honours per-agent overrides
        // for both buckets (spec §5.5). Useful dogfood signal —
        // also feeds into the `dbEnabled adoption` heuristic the
        // gap-closure plan asked us to track.
        // After the agent prewarm, so this log line isn't what forces the
        // first synchronous agent load in the middle of launch.
        Task { @MainActor in
            await AgentStore.prewarmTask?.value
            let allAgents = AgentManager.shared.agents
            let dbEnabledCount = allAgents.filter { $0.settings.dbEnabled }.count
            NSLog(
                "[Osaurus] AgentDB adoption: %d/%d agents have dbEnabled=true",
                dbEnabledCount,
                allAgents.count
            )
        }

        // Configure local notifications
        NotificationService.shared.configureOnLaunch()
        AttentionCenter.shared.installDefaultChannels()

        // Store review decisions arrive while a submission is pending.
        RegistryReviewWatcher.shared.start()

        // Welcome-credit auto-claim: instantiating the singleton installs its
        // identity/app-activation observers, and the bootstrap retries a
        // claim a previous (e.g. offline) session couldn't finish. The claim
        // is wallet-signed and idempotent server-side.
        WelcomeCreditService.shared.bootstrapAtLaunch()

        // Set up observers for server state changes
        setupObservers()

        // Start tracking the user's most-recently-active (non-Osaurus) app so
        // the opt-in screen-context snapshot can recover "what they were doing"
        // even when Osaurus is itself frontmost at send time. Cheap: a single
        // NSWorkspace activation observer.
        FrontmostAppTracker.shared.start()

        // Set up distributed control listeners (local-only management)
        setupControlNotifications()

        // Recover skipped subsystems if a degraded (safe-mode) launch turns
        // out healthy (clean /health). See `LaunchGuard.noteHealthyHealthCheck`.
        setupSafeModeRecovery()

        // Apply saved Start at Login preference on launch
        let launchedByCLI = ProcessInfo.processInfo.arguments.contains("--launched-by-cli")
        if !launchedByCLI {
            LoginItemService.shared.applyStartAtLogin(serverController.configuration.startAtLogin)
        }

        // Create status bar item, attach click handler, and overlay the
        // activity + VAD indicator dots. See `installStatusItem`.
        installStatusItem()

        // Start the main-thread watchdog to detect UI hangs. Enabled in
        // release too (with a more conservative threshold) so a field hang
        // leaves a unified-log breadcrumb diagnosable without a debugger.
        MainThreadWatchdog.shared.start()

        // Respond to macOS memory pressure: free reconstructible UI caches on
        // warning, and additionally unload idle (lease-free) model weights on
        // critical, so local models never push the system into swap while
        // sitting unused.
        MemoryPressureResponder.shared.start()
        ModelResidencyWakeObserver.shared.start()

        // Initialize directory access early so security-scoped bookmark is active
        _ = DirectoryPickerService.shared

        let shouldLoadPluginsAtStartup = !keychainDisabledTestMode && !LaunchGuard.shouldSkip(.plugins)
        shouldLoadPluginsAfterFirstServerStart = shouldLoadPluginsAtStartup
        if keychainDisabledTestMode {
            log.warning(
                "Keychain disabled by OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS=1; stored secrets will not be readable in this process"
            )
            LaunchGuard.markStartupComplete()
        } else if !shouldLoadPluginsAtStartup {
            // Tiered safe mode: plugins are the first subsystem we drop. Other
            // tiers (sandbox / distillation / auto model-load) are gated at
            // their own start sites below via `LaunchGuard.shouldSkip(...)`.
            NotificationService.shared.postSafeModeActive()
        }

        // Pre-warm cheap caches immediately for instant first window.
        _ = SpeechConfigurationStore.load()

        // Bind the local HTTP server before heavier optional startup work such
        // as provider connection, model-picker bundle metadata scans,
        // scheduler DB polling, sandbox registration, or Parakeet/CoreML
        // auto-load can occupy the main actor or accelerator.
        let serverStartupTask = Task { @MainActor in
            await serverController.startServer()
        }

        Task { @MainActor in
            await serverStartupTask.value
            if serverController.isRunning {
                completeFirstSuccessfulServerStart()
            } else {
                LaunchGuard.markStartupComplete()
            }
        }

        // Agents, skills and MCP servers an installer queued with
        // `osaurus import` while the app was closed. Applied after the
        // server binds so a large bundle never delays `/health`.
        Task { @MainActor [shouldLoadPluginsAtStartup] in
            await serverStartupTask.value
            await PendingImportProcessor.shared.processAtLaunch(waitForPlugins: shouldLoadPluginsAtStartup)
            // Plugins and imports have settled, so the export is the whole
            // document: the first launch takes sequence 0 ("as found"), a
            // later one records edits made while history wasn't watching.
            await ConfigHistoryRecorder.refreshLatestSequence()
            await ConfigApplier.noticeConfigDrift(.launch)
        }

        // Only warm the storage key when the user opted in to encryption.
        // The default plaintext posture needs no key, so launch never touches
        // the Keychain in that case.
        if StorageEncryptionPolicy.shared.isEncryptionEnabled {
            Task.detached(priority: .utility) {
                try? await StorageKeyManager.shared.prewarmCurrentKeyOffCooperativeExecutor()
            }
        }

        // Seed the identity-existence memo off the main thread so the first
        // `existsCached()` caller (RemoteProviderManager's managed-router gate,
        // reached from the periodic badge recompute) doesn't pay a synchronous
        // keychain probe on the main thread during a cold singleton init.
        if !keychainDisabledTestMode {
            MasterKey.warmExistsCacheInBackground()
        }

        // Seed channel credential availability (Keychain bot-token probes +
        // the iMessage helper digest check) off-main so the first prompt
        // preview / Settings recompute reads a cached answer instead of
        // paying a synchronous SecItemCopyMatching on the main thread.
        AgentChannelCredentialAvailability.shared.seedAllInBackground()

        // Resolve the user's login-shell PATH off-main now so host MCP servers and the Claude Code launcher
        // see version-manager toolchains (mise / nvm / asdf) without waiting on the probe later (#3024).
        LoginShellPath.prewarm()
        // Runs that start before the connect pass below (resumed runs,
        // automations) wait for their provider instead of failing on it.
        if !keychainDisabledTestMode || KeychainQueryHelpers.usesConnectedDesignProviders {
            RemoteProviderManager.launchConnectPending = true
        }
        Task { @MainActor in
            // Await the identity-existence seed before the first
            // `RemoteProviderManager.shared` touch below: its cold init
            // runs the managed-router gate, and racing the fire-and-forget
            // warm above means that gate can still pay a synchronous
            // keychain probe on the main thread (a reported launch hang).
            // Its own guard (rather than folding into the block below) keeps
            // the exact provider-connect gate the keychain-disabled source
            // policy asserts on.
            if !keychainDisabledTestMode {
                await MasterKey.seedExistsCacheOffMainActor()
            }
            if !keychainDisabledTestMode {
                // MCP and remote-provider startup connects run concurrently:
                // one slow or unreachable MCP server must not delay every
                // model provider (each connect has its own timeout and
                // bounded transient retry inside its manager).
                async let mcpConnects: Void = MCPProviderManager.shared.connectEnabledProviders()
                async let remoteConnects: Void =
                    RemoteProviderManager.shared.connectEnabledProviders()
                _ = await (mcpConnects, remoteConnects)
                // Touch the search-provider manager so its one-time migration
                // of osaurus.search plugin keys runs at launch, not lazily on
                // the first web_search call / Settings visit.
                _ = SearchProviderManager.shared
                // Same for the superseded osaurus.browser plugin: copy each
                // agent's exact WebKit profile UUID into the native session
                // catalog so existing sign-ins carry over to Browser Use.
                BrowserPluginMigration.migrateIfNeeded()
            } else if KeychainQueryHelpers.usesConnectedDesignProviders {
                // The design build can reconnect its own model providers
                // without enabling identity, plugin or workspace services.
                await RemoteProviderManager.shared.connectEnabledProviders()
            }
            // Superseded Apple app plugins → built-in Apple Apps: drop any
            // ticked legacy plugin tools on custom agents and enable the owning
            // app so those agents keep working (installed plugins only; the
            // Tools/ scan runs off-main). Shows the one-time notice. No
            // Keychain involved.
            await AppleAppsPluginMigration.migrateIfNeededAtLaunch()
            await MediaGenerationCoordinator.shared.refreshCloudCatalog()
            await MediaGenerationCoordinator.shared.resumePendingJobs()
            await ModelPickerItemCache.shared.prewarmModelCache()
        }

        // NOTE: an earlier build pre-warmed NSOpenPanel here (3s after launch)
        // to move the cold ViewBridge file-picker cost off the user's first
        // click. Production Sentry data (APPLE-MACOS-1AG, 20 users in one day
        // on 0.22.12) showed the prewarm itself blocked the main thread for
        // 3s+ — the launch window is exactly when the machine is most
        // contended, so the deferred init still stalled inside
        // `-[NSSavePanel _initBridgeAndStuff]` waiting on the remote service.
        // The prewarm is intentionally removed: the one-time cost belongs on
        // an explicit user action (where the beachball is attributable and
        // rare), not injected into every launch.

        // VecturaKit inits run sequentially. Memory DB opens first because
        // MemorySearchService.initialize() needs it for reverse maps.
        // MetalGate serializes CoreML/MLX at runtime; this task is only held
        // for startup sequencing of orphan recovery + activity tracking below.
        // Databases open through `OsaurusStorageOpener`, which sniffs each
        // file and only asks for the key when it is SQLCipher-encrypted; each
        // `*Database.shared.open()` parks on `StorageMutationGate` while
        // convergence or a key rotation is in flight.
        let embeddingInitTask = Task.detached(priority: .utility) {
            // Converge on-disk storage to the selected posture (default:
            // plaintext) before opening anything. For existing encrypted
            // installs this decrypts in place while the key is still available;
            // for plaintext installs it is a fast no-op. Runs under the storage
            // mutation gate so lazy opens park until it finishes.
            await StorageMigrationCoordinator.shared.convergeOnLaunch()

            // Only encrypted mode needs the Keychain key resident before we
            // open SQLCipher databases. Await the prewarm before the cache gate
            // so storage-dependent init isn't skipped purely because the
            // (separately dispatched) launch prewarm hasn't landed yet. Uses
            // the off-cooperative variant so it never pins a Swift cooperative
            // thread inside the synchronous Keychain read. In plaintext mode
            // no key is required, so storage-dependent services always come up.
            if StorageEncryptionPolicy.shared.isEncryptionEnabled {
                var prewarmError: Error?
                do {
                    try await StorageKeyManager.shared.prewarmCurrentKeyOffCooperativeExecutor()
                } catch {
                    prewarmError = error
                }
                guard StorageKeyManager.shared.hasCachedKey else {
                    MemoryLogger.database.error(
                        "Storage-dependent search/index services disabled — storage key is not already unlocked"
                    )
                    // Memory, methods, file history and the tool index stay
                    // closed; say so in Data & Storage and /health.
                    StorageMigrationCoordinator.recordKeyUnavailable(
                        prewarmError ?? StorageKeyError.keyUnavailableForExistingData
                    )
                    return
                }
            }
            var memoryDBOpened = false
            var lastMemoryOpenError: Error?
            for attempt in 1 ... 3 {
                do {
                    try MemoryDatabase.shared.open()
                    memoryDBOpened = true
                    break
                } catch {
                    lastMemoryOpenError = error
                    MemoryLogger.database.error("Memory database open attempt \(attempt)/3 failed: \(error)")
                    if attempt < 3 {
                        try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                    }
                }
            }
            if memoryDBOpened {
                await MemorySearchService.shared.initialize()
            } else {
                MemoryLogger.database.error("Memory system disabled — database failed to open after 3 attempts")
                // Preserve the real cause so diagnostics can classify it
                // (key-locked vs corrupt vs migration) and offer recovery.
                PersistenceHealth.shared.recordDatabaseOpenFailure(
                    subsystem: StorageRecoveryService.Store.memory.rawValue,
                    error: lastMemoryOpenError
                        ?? MemoryDatabaseError.failedToOpen("open failed after 3 attempts"),
                    path: OsaurusPaths.memoryDatabaseFile().path
                )
            }

            do {
                try MethodDatabase.shared.open()
            } catch {
                PersistenceHealth.shared.recordDatabaseOpenFailure(
                    subsystem: StorageRecoveryService.Store.method.rawValue,
                    error: error,
                    path: OsaurusPaths.methodsDatabaseFile().path
                )
            }
            await MethodSearchService.shared.initialize()

            do {
                try FileHistoryDatabase.shared.open()
            } catch {
                PersistenceHealth.shared.recordDatabaseOpenFailure(
                    subsystem: StorageRecoveryService.Store.fileHistory.rawValue,
                    error: error,
                    path: OsaurusPaths.fileHistoryDatabaseFile().path
                )
            }

            do {
                try ToolDatabase.shared.open()
            } catch {
                PersistenceHealth.shared.recordDatabaseOpenFailure(
                    subsystem: StorageRecoveryService.Store.tool.rawValue,
                    error: error,
                    path: OsaurusPaths.toolIndexDatabaseFile().path
                )
            }
            await ToolSearchService.shared.initialize()

            await SkillSearchService.shared.initialize()

            await ToolIndexService.shared.syncFromRegistry(rebuildVectorIndex: false)
        }
        launchEmbeddingInitTask = embeddingInitTask
        // Start activity tracking, drain any pending sessions left over from
        // the previous launch, and arm the periodic consolidator.
        Task { @MainActor in
            await embeddingInitTask.value
            if MemoryDatabase.shared.isOpen {
                ActivityTracker.shared.start()
                await MemoryService.shared.recoverOrphanedSignals()
                // Tiered safe mode: skip background distillation if a crash
                // loop escalated past the distillation threshold.
                if !LaunchGuard.shouldSkip(.distillation) {
                    await MemoryConsolidator.shared.start()
                    // Large local core models fail the launch drain's
                    // residency gate; re-drain whenever the model
                    // actually gets loaded (see MemoryService).
                    await MemoryService.shared.armResidencyDrainOnModelLoad()
                }
            }
        }

        // Indexes built by a different embedding model than this launch's
        // profile are rebuilt in the background; search uses text matching
        // for a store until its rebuild lands.
        Task { @MainActor in
            await embeddingInitTask.value
            await EmbeddingIndexMaintenance.shared.runAfterLaunch()
        }

        // Before any window, so Home seeds from the upgraded workflows: an
        // unedited default workflow takes its new bundled version, so its
        // widget fits its output; a Start card or walkthrough left from an
        // earlier build gives way to Start here.
        TeamSeeder.upgradeUneditedDefaultWorkflows()
        HomeStartCardRetirement.run()

        Task { @MainActor in
            await embeddingInitTask.value
            // Watch before resuming: a resumed run that fails again counts
            // toward self-heal.
            WorkflowSelfHealMonitor.shared.start()
            WorkflowRunService.shared.resumeAbandonedRuns()
            WorkflowInstallCoordinator.shared.resumeAfterLaunch()
            WorkflowInstallToasts.shared.start()
        }

        // Incremental knowledge index pass so collection folder changes
        // made while the app was closed are picked up, then live folder
        // watching for changes made while it runs. Waits for the embedder
        // init to avoid competing with it; hash-incremental, so an
        // unchanged corpus costs one folder scan per collection.
        Task { @MainActor in
            await embeddingInitTask.value
            // The registry now loads off-main after the cold `shared` touch;
            // wait for that snapshot so the startup pass indexes the real
            // collection set instead of an empty pre-load array.
            await KnowledgeManager.shared.ensureLoaded()
            KnowledgeManager.shared.scheduleIndexAll()
            KnowledgeFolderWatcher.shared.start()
        }

        // Bundles added or removed in Finder refresh the Local Models lists.
        LocalModelsFolderWatcher.shared.start()

        // Setup global hotkey for Chat overlay (configured)
        applyChatHotkey(ChatConfigurationStore.load().hotkey)

        // Speech loads on first mic use, except for always-listening VAD,
        // which needs it resident from launch. Tiered safe mode can skip auto
        // model-load entirely (a crashing model bundle is a common
        // startup-crash cause).
        Task { @MainActor in
            await serverStartupTask.value
            if !LaunchGuard.shouldSkip(.autoModelLoad), Self.vadNeedsSpeechAtLaunch() {
                await SpeechService.shared.autoLoadIfNeeded()
            }
        }

        // Initialize VAD service if enabled
        initializeVADService()

        // Setup VAD detection notification listener
        setupVADNotifications()

        // Initialize Transcription Mode service
        initializeTranscriptionModeService()

        // Load events (migrating legacy schedules, watchers and channel
        // routes on first launch) and arm the schedule and folder sources
        // before channel transports start delivering messages.
        EventManager.shared.start()

        // Surface the first run of an n8n workflow as a toast even when
        // Settings is closed (approve-on-first-contact).
        AgentChannelFirstContactNotifier.shared.install()
        // Tell the user when a channel stops receiving, even with Settings closed.
        AgentChannelHealthNotifier.shared.install()

        if !keychainDisabledTestMode {
            Task.detached(priority: .utility) {
                await AgentChannelTransportSupervisor.shared.startFromLaunch()
            }
        }

        // Workspaces: pair with every shared agent the user hasn't connected
        // to yet, so a teammate who opens Osaurus finds the roster ready to
        // chat without visiting the tab. Deferred past the launch burst; the
        // sweep itself is a no-op without the Router or an identity, and
        // re-runs (throttled) on app activation.
        if !keychainDisabledTestMode {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(8))
                WorkspaceSyncService.shared.start()
            }
        }

        // Start sandbox tool registrar. Internally awaits container
        // auto-start before the initial `registerTools` call, so the first
        // compose for the active agent sees real sandbox tools instead of
        // the placeholder. (Replaces a separate `Task.detached` startContainer
        // call that used to race the registrar's first registration.)
        // Tiered safe mode can skip the Linux sandbox VM (a heavy, crash-prone
        // subsystem) while keeping the rest of the server alive.
        if (!keychainDisabledTestMode || keychainDisabledSandboxMode) && !LaunchGuard.shouldSkip(.sandbox) {
            SandboxToolRegistrar.shared.start()
        }

        // Present the initial user-facing window. The 300 ms defer keeps
        // window-server frames clean during the loud first second of launch:
        //
        //  - It lets the services started above settle so their first
        //    `NSPanel`/`orderFrontRegardless` calls don't share a frame
        //    with the onboarding/chat window, which is when stray "old
        //    window" flashes surface.
        //  - `ToastWindowController` `setup()`
        //    builds a transparent overlay panel and orders it front;
        //    we run it *after* the user-facing window in the same Task
        //    so it can't paint in its place during launch.
        //  - The SwiftUI Settings-placeholder key observer
        //    (`suppressSwiftUISettingsPlaceholder`) is torn down here. By
        //    the time our window is on screen, Cmd+, routes through
        //    `settingsCommand` and AppKit won't auto-present the
        //    placeholder again.
        // Full-distribution installs carry Raptor 0.7 inside the app bundle.
        // Seed it into the models directory now (an APFS clone, so normally
        // milliseconds) so onboarding's Create Agent step can skip the brain
        // download. No-op on the light build and on later launches.
        Task.detached(priority: .utility) {
            BundledModelSeeder.seedIfNeeded()
        }
        // Agents on a retired Raptor move to Raptor 0.7 once the download
        // the Classic upgrade screen started has landed.
        RaptorUpgrade.start()

        let presentOnboarding = OnboardingService.shared.shouldShowOnboarding
        // Login-item and CLI launches stay hidden in the menu bar (#2609).
        let silentLaunch = isSilentLaunch
        let userInitiatedLaunch = isUserInitiatedLaunch(notification) && !silentLaunch
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)  // 300ms

            // final sweep for the Tahoe placeholder suppression. no op
            // on Sequoia (observers never installed)
            if #available(macOS 26.0, *) {
                sweepSwiftUISettingsPlaceholder()
            }

            if #unavailable(macOS 26.0) {
                await Task.yield()
                try? await Task.sleep(nanoseconds: 50_000_000)  // 50ms
            }

            if keychainDisabledTestMode && !keychainDisabledUIPresentationMode {
                // Headless live-proof launches only need the local HTTP server.
            } else if presentOnboarding && !silentLaunch {
                showOnboardingWindow()
            } else if userInitiatedLaunch {
                presentInitialWindow(coldStart: true)
            } else {
                log.info("Non-default launch — skipping default chat window")
            }

            if keychainDisabledTestMode && !keychainDisabledUIPresentationMode {
                ProcessInfo.processInfo.disableAutomaticTermination(
                    "Osaurus keychain-free headless live proof server"
                )
            }

            if !keychainDisabledTestMode {
                ToastWindowController.shared.setup()
            }
            if DevelopmentDesignInspector.isAvailable {
                DevelopmentDesignInspector.show()
            }

            // Existing users who upgraded from a build without the onboarding
            // consent step never made a telemetry choice, so nothing is sent
            // for them. Ask once now (the toast overlay host is up) rather than
            // silently deciding for them. New users / re-onboarders made the
            // choice in onboarding, so this is gated to the no-onboarding path.
            if !keychainDisabledTestMode && !presentOnboarding {
                if silentLaunch {
                    // No window to host the alert yet; ask on the first
                    // foreground activation instead so upgraders whose only
                    // launches are login-item/CLI still get the one-time ask.
                    self.telemetryConsentDeferredToActivation = true
                } else {
                    maybePromptForTelemetryConsent()
                }

                // Router-served announcements (launches, events). Fetched
                // ~2s after launch, past the consent prompt's own 900ms
                // settle so the two can never race for a scope; if consent
                // is still pending the eligibility gate defers to the next
                // activation. Silent launches skip it here;
                // `applicationDidBecomeActive` re-checks on the next
                // foreground activation (throttled by the service).
                if !silentLaunch {
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(2))
                        await AnnouncementsService.shared.refreshIfDue(trigger: .launch)
                        self?.presentAnnouncementIfEligible()
                        // Help replies: a request only while the user has a
                        // report that is not closed, so the rail's Help dot
                        // is right without them opening the page.
                        await SupportService.shared.refreshIfDue(trigger: .launch)
                    }
                }
            }

            // tear down the Tahoe placeholder observers
            if #available(macOS 26.0, *) {
                for name in Self.swiftUISettingsPlaceholderNotifications {
                    NotificationCenter.default.removeObserver(
                        self,
                        name: name,
                        object: nil
                    )
                }
            }

            if !keychainDisabledTestMode {
                // Copy legacy secrets into Keys. Re-runs after plugins load
                // so declared plugin secrets are picked up too.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1))
                    CredentialMigration.scheduleRun()
                    CredentialMigration.observeUnlock()
                    await SignInSessionSync.run()
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1.5))
                    // These prewarms each realize a heavy SwiftUI view graph
                    // synchronously on the main thread. That's a worthwhile
                    // trade on a healthy machine, but on a device that's in low
                    // power mode or already under thermal pressure the same
                    // realization runs several times slower and can blow past
                    // the app-hang watchdog for work the user never asked for.
                    // Skip speculative warming in that state and let the first
                    // real open pay its own (unavoidable) cost instead.
                    guard !Self.isUnderResourcePressure else { return }
                    // Highlightr's first touch evaluates highlight.js in a
                    // JSContext; warm it on a background thread now so the
                    // first code block a chat cell renders doesn't pay the
                    // engine boot on main.
                    prewarmHighlightrOffMain()
                    // Same for the agent-secret account memo: the chat-preview
                    // compose reads it synchronously, and headless composers
                    // (HTTP, subagents, channels) never run the ChatView
                    // prewarm, so seed it here for the whole process.
                    AgentSecretsKeychain.prewarmAccounts()
                    // Warm ChatView's (deep, slow-to-realize) generic metadata,
                    // spaced out so it doesn't stack onto the work above
                    // into a single main-thread stall during the launch settle.
                    try? await Task.sleep(for: .seconds(1.0))
                    guard !Self.isUnderResourcePressure else { return }
                    // Warm the sessions manager's first read through the
                    // database queue off the main actor before the ChatView
                    // prewarm makes it the first toucher of
                    // `ChatSessionsManager.shared` on main.
                    await ChatSessionsManager.prewarmShared()
                    ChatWindowManager.shared.prewarmChatView()
                    // And the menu-bar popover content, so the first click on
                    // the status item doesn't pay the panel's first realization.
                    try? await Task.sleep(for: .seconds(1.0))
                    guard !Self.isUnderResourcePressure else { return }
                    self?.prewarmStatusPanel()
                }
            }
        }

        // Start Sparkle at launch so update checks run whenever the app is
        // open. First access instantiates the lazy updater controller, which
        // also arms Sparkle's own 24h scheduled check cycle for long-running
        // sessions. Delayed a few seconds so it stays clear of the busy
        // launch window (server bind, prewarms, database opens). After that
        // settle, wait until a real chat window has been shown (or 60s) so
        // the Sparkle alert appears over chat, not Settings.
        if !keychainDisabledTestMode {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                // Sparkle's first XPC/installer-status setup runs on the main
                // thread and has hung for seconds on memory-starved machines.
                // Wait out resource pressure before arming the check cycle.
                while Self.isUnderResourcePressure {
                    try? await Task.sleep(for: .seconds(30))
                }
                var waited: TimeInterval = 0
                while !SparkleChatGate.chatHasBeenShown && waited < 60 {
                    try? await Task.sleep(for: .seconds(1))
                    waited += 1
                }
                self?.updater.checkForUpdatesInBackground()
            }
        }
    }

    /// One-time telemetry consent prompt for users upgrading from a build that
    /// predates the onboarding consent step. Their decision is `undecided`, so
    /// nothing is sent yet; this asks explicitly rather than ever defaulting
    /// them on. No-ops on keyless builds and once any choice is recorded
    /// (`needsConsentDecision`), so it shows at most once and never to users
    /// who already chose.
    ///
    /// Hosted in the user's landing app window (a chat window)
    /// so it behaves like an app modal and recedes when Osaurus is deactivated,
    /// falling back to the screen-level toast overlay only if no app window is
    /// up. Any dismissal (the "Not Now" button or a tap outside) records a
    /// decline: we treat "didn't say yes" as off.
    @MainActor
    private func maybePromptForTelemetryConsent() {
        let telemetry = TelemetryService.shared
        guard telemetry.needsConsentDecision else { return }

        Task { @MainActor in
            // Let the initial window settle so the alert has somewhere to
            // render and isn't lost in the launch churn.
            try? await Task.sleep(nanoseconds: 900_000_000)  // 900ms
            guard telemetry.needsConsentDecision else { return }

            // Host the prompt inside whatever app window the user landed on
            // (a chat window) so it behaves like an app modal —
            // recedes when Osaurus is deactivated — rather than the toast
            // overlay panel, which sits at status-bar level across all spaces
            // and would hover above other apps. The toast scope is only a
            // last-resort fallback if no app window is up.
            let scope: ThemedAlertScope
            if let chatId = ChatWindowManager.shared.lastFocusedWindowId,
                ChatWindowManager.shared.windowExists(id: chatId) {
                scope = .chat(chatId)
            } else {
                scope = .toastOverlay
            }
            let requestId = UUID()
            ThemedAlertCenter.shared.present(
                ThemedAlertRequest(
                    id: requestId,
                    title: "Help improve Osaurus",
                    message: L(
                        "Osaurus can send anonymous usage data to help us understand how it's used and improve it."
                    ),
                    accessory: AnyView(TelemetryConsentDetails()),
                    buttons: [
                        .cancel(L("Not Now")) {
                            telemetry.setEnabled(false)
                        },
                        .primary(L("Share Anonymous Data")) {
                            telemetry.setEnabled(true)
                        },
                    ],
                    width: 420,
                    onDismiss: { [weak self] in
                        ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId)
                        // On an upgrade launch this prompt precedes the
                        // first-run announcement, which defers while it is up
                        // and otherwise waits for the next activation. Chain
                        // it so it lands in the same session.
                        self?.presentAnnouncementIfEligible()
                    }
                ),
                scope: scope
            )
        }
    }

    /// The body of the consent prompt below its one-line summary: the privacy
    /// guarantees as a scannable icon list (one per line) followed by a quiet
    /// caption pointing to where the choice can be changed. Lifting these out
    /// of a dense paragraph keeps each promise legible at a glance.
    private struct TelemetryConsentDetails: View {
        @Environment(\.theme) private var theme

        private struct Point: Identifiable {
            let id = UUID()
            let icon: String
            let text: LocalizedStringKey
        }

        private let points: [Point] = [
            Point(icon: "lock.shield", text: "No chats, prompts, files, or keys"),
            Point(icon: "person.crop.circle.badge.xmark", text: "No accounts or device profiles"),
            Point(icon: "eye.slash", text: "Nothing is tied to you"),
        ]

        var body: some View {
            VStack(spacing: theme.space.s20) {
                // Leading-aligned + fixed-width icons so the symbols form a
                // tidy column; `fixedSize` shrinks the block to its widest row
                // so the outer frame can center it as a unit.
                VStack(alignment: .leading, spacing: theme.space.s14) {
                    ForEach(points) { point in
                        HStack(spacing: theme.space.s12) {
                            Image(systemName: point.icon)
                                .glyphSize(.body, weight: .medium)
                                .foregroundColor(theme.text.link)
                                .frame(width: 22)
                            Text(point.text, bundle: .module)
                                .font(SettingsFont.caption)
                                .foregroundColor(theme.text.secondary)
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)

                Text("You can change this anytime in Settings → Privacy.", bundle: .module)
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, theme.space.s6)
        }
    }

    /// Present whatever window makes sense on a launch (or dock-icon reopen)
    /// where onboarding is already complete: focus existing chat windows if
    /// any are open, otherwise pop a fresh chat overlay.
    ///
    /// Deployment target is macOS 15, so we use the post-macOS-14
    /// `activate(options:)` API directly (the legacy
    /// `.activateIgnoringOtherApps` flag was deprecated in 14).
    /// Whether the user opened the app directly, versus macOS launching us to
    /// service something specific. `NSApplicationLaunchIsDefaultLaunchKey` is
    /// `false` for App Intent, deeplink/URL, notification-action, and
    /// state-restoration launches; those flows present their own window (e.g. a
    /// background-task "View Chat" toast), so we must not also pop an empty chat.
    private func isUserInitiatedLaunch(_ notification: Notification) -> Bool {
        (notification.userInfo?["NSApplicationLaunchIsDefaultLaunchKey"] as? Bool) ?? true
    }

    /// Launches that should come up silently in the menu bar with no window:
    /// a Start-at-Login launch (parent process is loginwindow; login-item
    /// launches still report `NSApplicationLaunchIsDefaultLaunchKey`, so the
    /// default-launch check alone can't catch them) and a launch triggered by
    /// the CLI, which only needs the server running. Inconclusive parent
    /// lookups fall through to the normal visible-launch path.
    /// Must be evaluated during `applicationDidFinishLaunching`; the current
    /// AppleEvent that carries `keyAELaunchedAsLogInItem` is only valid there.
    private var isSilentLaunch: Bool {
        if ProcessInfo.processInfo.arguments.contains("--launched-by-cli") {
            return true
        }
        if let event = NSAppleEventManager.shared().currentAppleEvent,
            event.eventID == kAEOpenApplication,
            event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
                == keyAELaunchedAsLogInItem
        {
            return true
        }
        if let parent = NSRunningApplication(processIdentifier: getppid()),
            parent.bundleIdentifier == "com.apple.loginwindow"
        {
            return true
        }
        return false
    }

    /// Launch and Dock icon click: bring back the window the person was
    /// last looking at, exactly as they left it — see
    /// `AppReopenPolicy`. Opens a chat only when there is nothing to bring
    /// back.
    @MainActor
    /// `coldStart`: the launch itself, which opens on Home (never after
    /// onboarding, which takes another path and lands on Home itself).
    private func presentInitialWindow(coldStart: Bool = false) {
        if NSApp.isHidden { NSApp.unhide(nil) }
        _ = NSRunningApplication.current.activate(options: .activateAllWindows)
        let opensHome = HomePreferences.opensHomeAtLaunch(isColdStart: coldStart, onboardingShown: false)

        let chats = ChatWindowManager.shared.nsWindowsByID
        let windows = WindowFocusHistory.shared.mostRecentFirst(Array(chats.values))
        let candidates = windows.map { window in
            AppReopenPolicy.Candidate(isOnScreen: window.isVisible, isMinimized: window.isMiniaturized, isChat: true)
        }
        guard let index = AppReopenPolicy.pick(candidates),
            let chatId = chats.first(where: { $0.value === windows[index] })?.key
        else {
            if opensHome {
                ChatWindowManager.shared.showHomeSurface()
                chatOverlayDidShow()
            } else {
                showChatOverlay()
            }
            return
        }
        if opensHome { ChatWindowManager.shared.windowState(id: chatId)?.showMainSurfaceFromRail(.home) }
        ChatWindowManager.shared.showWindow(id: chatId)
    }

    // MARK: - VAD Service

    private static func vadNeedsSpeechAtLaunch() -> Bool {
        let vadConfig = VADConfigurationStore.load()
        return vadConfig.vadModeEnabled && !vadConfig.enabledAgentIds.isEmpty
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private func initializeVADService() {
        let vadConfig = VADConfigurationStore.load()
        guard vadConfig.vadModeEnabled, !vadConfig.enabledAgentIds.isEmpty else { return }

        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            log.info(
                "VAD auto-start skipped — microphone permission not yet authorized; user must re-enable from Voice settings"
            )
            return
        }

        Task { @MainActor in
            // wait for speech model to be loaded (up to 30 seconds)
            let speechService = SpeechService.shared
            var attempts = 0
            while !speechService.isModelLoaded && attempts < 60 {
                try? await Task.sleep(nanoseconds: 500_000_000)  // 500ms
                attempts += 1
            }

            if speechService.isModelLoaded {
                do {
                    try await VADService.shared.start()
                    log.info("VAD service started successfully on app launch")
                } catch {
                    log.error("Failed to start VAD service: \(error.localizedDescription, privacy: .public)")
                }
            } else {
                log.error("VAD service not started — speech model not loaded after 30s")
            }
        }
    }

    // MARK: - Transcription Mode Service

    private func initializeTranscriptionModeService() {
        // Initialize the transcription mode service and register hotkey if enabled
        TranscriptionModeService.shared.initialize()
        log.debug("Transcription mode service initialized")
    }

    private func setupVADNotifications() {
        // Listen for agent detection from VAD service
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleVADAgentDetected(_:)),
            name: .vadAgentDetected,
            object: nil
        )

        // Listen for requests to show main window
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleShowMainWindow(_:)),
            name: NSNotification.Name("ShowMainWindow"),
            object: nil
        )

        // Listen for requests to show voice settings
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleShowVoiceSettings(_:)),
            name: NSNotification.Name("ShowVoiceSettings"),
            object: nil
        )

        // Listen for requests to show Settings
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleShowManagement(_:)),
            name: NSNotification.Name("ShowManagement"),
            object: nil
        )

        // Route "user tapped speaker but model isn't ready" to the TTS settings tab.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOpenTTSSettings(_:)),
            name: .openTTSSettingsRequested,
            object: nil
        )

        // Listen for chat view closed to resume VAD
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleChatViewClosed(_:)),
            name: .chatViewClosed,
            object: nil
        )

        // Listen for requests to close chat overlay (from silence timeout)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCloseChatOverlay(_:)),
            name: .closeChatOverlay,
            object: nil
        )
    }

    @objc private func handleChatViewClosed(_ notification: Notification) {
        log.debug("Chat view closed, checking if VAD should resume…")
        Task { @MainActor in
            // Resume VAD if it was paused
            await VADService.shared.resumeAfterChat()
        }
    }

    @objc private func handleCloseChatOverlay(_ notification: Notification) {
        log.debug("Close chat overlay requested (silence timeout)")
        Task { @MainActor in
            closeChatOverlay()
        }
    }

    @objc private func handleVADAgentDetected(_ notification: Notification) {
        guard let detection = notification.object as? VADDetectionResult else { return }

        Task { @MainActor in
            log.debug("VAD detected agent: \(detection.agentName, privacy: .public)")

            // Check if a window for this agent already exists
            let existingWindows = ChatWindowManager.shared.findWindows(byAgentId: detection.agentId)

            let targetWindowId: UUID
            if let existing = existingWindows.first {
                // Focus existing window for this agent
                log.debug("Found existing window for agent, focusing")
                ChatWindowManager.shared.showWindow(id: existing.id)
                targetWindowId = existing.id
            } else {
                // Create a new chat window for the detected agent
                log.debug("Creating new chat window for agent")
                targetWindowId = ChatWindowManager.shared.createWindow(agentId: detection.agentId)
            }

            log.debug(
                "VAD target window: \(targetWindowId, privacy: .public), windowCount=\(ChatWindowManager.shared.windowCount)"
            )

            // Pause VAD when handling voice input
            await VADService.shared.pause()

            // Start voice input in chat after a delay (let VAD stop and UI settle)
            let vadConfig = VADConfigurationStore.load()
            if vadConfig.autoStartVoiceInput {
                try? await Task.sleep(nanoseconds: 200_000_000)  // 200ms - fast handoff
                log.debug("Triggering voice input in chat for window \(targetWindowId, privacy: .public)")
                NotificationCenter.default.post(
                    name: .startVoiceInputInChat,
                    object: targetWindowId  // Target specific window
                )
            }

            NotificationCenter.default.post(name: .chatOverlayActivated, object: nil)
        }
    }

    @objc private func handleShowMainWindow(_ notification: Notification) {
        Task { @MainActor in
            showChatOverlay()
        }
    }

    @objc private func handleShowVoiceSettings(_ notification: Notification) {
        Task { @MainActor in
            showManagementWindow(initialTab: .voice)
        }
    }

    @objc private func handleShowManagement(_ notification: Notification) {
        Task { @MainActor in
            showManagementWindow()
        }
    }

    @objc private func handleOpenTTSSettings(_ notification: Notification) {
        Task { @MainActor in
            ManagementStateManager.shared.voiceSubTabRequest = VoiceTab.textToSpeech.rawValue
            showManagementWindow(initialTab: .voice)
        }
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if TemplateImportRouter.isTemplateFile(url) {
                Task { @MainActor in TemplateImportRouter.open(fileURL: url) }
                continue
            }
            handleDeepLink(url)
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Task { @MainActor in
            // Show onboarding if not completed (mandatory step)
            if OnboardingService.shared.shouldShowOnboarding {
                self.showOnboardingWindow()
                return
            }

            self.presentInitialWindow()
        }

        // Handled above. AppKit's own reopen ignores panels (every chat
        // window), so it could restore a different window than the one
        // the person was in.
        return false
    }

    /// Foreground activation. Many users leave the app running for days, so
    /// time-window features (router announcements) must re-check here — a
    /// launch-only check would miss them. `AnnouncementsService`'s own
    /// throttle and seen keys make this a cheap no-op when nothing is live
    /// or everything has been dismissed.
    public func applicationDidBecomeActive(_ notification: Notification) {
        let promptForConsent = telemetryConsentDeferredToActivation
        telemetryConsentDeferredToActivation = false

        // Give the activation (window ordering, focus restoration) a beat to
        // settle so the alert lands in the window the user actually sees.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)  // 500ms
            if promptForConsent {
                self?.maybePromptForTelemetryConsent()
            }
            // Foreground activation is the second natural fetch trigger for
            // announcements; the service throttles it (30 min) so rapid app
            // switching never turns into a stream of feed requests.
            await AnnouncementsService.shared.refreshIfDue(trigger: .activation)
            self?.presentAnnouncementIfEligible()
            // Replies to the user's open Help reports, at most once per 5
            // minutes, then polled while the app stays in front. No open
            // report, no request.
            await SupportService.shared.refreshIfDue(trigger: .activation)
            SupportService.shared.startPolling { NSApp.isActive }
        }
    }

    // MARK: - Dock Menu

    public func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        if InstanceActions.isAvailable {
            menu.addItem(instancesDockMenuItem())
            menu.addItem(NSMenuItem.separator())
        }
        menu.addItem(NSMenuItem(title: "New Chat", action: #selector(dockNewChat), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Agents", action: #selector(dockShowAgents), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Workflows", action: #selector(dockShowWorkflows), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Settings", action: #selector(dockShowSettings), keyEquivalent: ""))
        #if DEBUG
            menu.addItem(NSMenuItem.separator())
            menu.addItem(
                NSMenuItem(title: "Reset Onboarding", action: #selector(dockResetOnboarding), keyEquivalent: "")
            )
            menu.addItem(
                NSMenuItem(title: "Replay Onboarding Intro", action: #selector(dockReplayOnboarding), keyEquivalent: "")
            )
            menu.addItem(onboardingDebugMenu())
            menu.addItem(
                NSMenuItem(
                    title: "Reset Announcements & Fetch",
                    action: #selector(dockResetAnnouncements),
                    keyEquivalent: ""
                )
            )
            menu.addItem(
                NSMenuItem(
                    title: "Reset & Test Import History Prompt",
                    action: #selector(dockResetImportHistoryPrompt),
                    keyEquivalent: ""
                )
            )
        #endif
        return menu
    }

    /// "Instance: <name>" submenu: switch, create, rename, reset, delete, reveal.
    private func instancesDockMenuItem() -> NSMenuItem {
        let document = (try? InstanceRegistry.load()) ?? nil
        let currentId = InstanceActions.currentInstanceId
        let submenu = NSMenu()

        let ids = [InstanceRegistry.defaultInstanceId] + (document?.instances.map(\.id) ?? [])
        for id in ids {
            let item = NSMenuItem(
                title: InstanceActions.displayName(of: id, in: document),
                action: #selector(dockSwitchInstance(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = id
            item.state = id == currentId ? .on : .off
            submenu.addItem(item)
        }

        submenu.addItem(NSMenuItem.separator())
        submenu.addItem(dockInstanceAction(L("New Instance…"), #selector(dockNewInstance)))
        let inDefault = currentId == InstanceRegistry.defaultInstanceId
        if !inDefault {
            submenu.addItem(dockInstanceAction(L("Rename This Instance…"), #selector(dockRenameInstance)))
            submenu.addItem(dockInstanceAction(L("Reset This Instance…"), #selector(dockResetInstance)))
        }

        let deletable = document?.instances ?? []
        if !deletable.isEmpty {
            let deleteMenu = NSMenu()
            for instance in deletable {
                let item = NSMenuItem(title: instance.name, action: #selector(dockDeleteInstance(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = instance.id
                deleteMenu.addItem(item)
            }
            let deleteItem = NSMenuItem(title: L("Delete Instance"), action: nil, keyEquivalent: "")
            deleteItem.submenu = deleteMenu
            submenu.addItem(deleteItem)
        }

        submenu.addItem(NSMenuItem.separator())
        submenu.addItem(dockInstanceAction(L("Show Instance in Finder"), #selector(dockRevealInstance)))

        let currentName = InstanceActions.displayName(of: currentId, in: document)
        let root = NSMenuItem(title: L("Instance: \(currentName)"), action: nil, keyEquivalent: "")
        root.submenu = submenu
        return root
    }

    private func dockInstanceAction(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func dockSwitchInstance(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        InstanceActions.confirmSwitch(to: id)
    }

    @objc private func dockNewInstance() {
        InstanceActions.promptCreate()
    }

    @objc private func dockRenameInstance() {
        InstanceActions.promptRenameCurrent()
    }

    @objc private func dockResetInstance() {
        InstanceActions.confirmResetCurrent()
    }

    @objc private func dockDeleteInstance(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        InstanceActions.confirmDelete(id)
    }

    @objc private func dockRevealInstance() {
        InstanceActions.revealCurrentInFinder()
    }

    @objc private func dockNewChat() {
        showChatOverlay()
    }

    @objc private func dockShowAgents() {
        showManagementWindow(initialTab: .agents)
    }

    @objc private func dockShowWorkflows() {
        showManagementWindow(initialTab: .workflows)
    }

    @objc private func dockShowSettings() {
        showManagementWindow(initialTab: nil)
    }

    #if DEBUG
        @objc private func dockResetOnboarding() {
            OnboardingService.shared.resetOnboarding()
            showOnboardingWindow(forceFresh: true)
        }

        @objc private func dockReplayOnboarding() {
            showOnboardingWindow(forceFresh: true)
        }

        /// Pace and time-of-day overrides for inspecting the onboarding
        /// choreography.
        private func onboardingDebugMenu() -> NSMenuItem {
            let defaults = UserDefaults.standard
            let submenu = NSMenu()
            let speed = OnboardingChoreography.speed
            for (title, value) in [("Pace 1×", 1.0), ("Pace 0.25×", 0.25)] {
                let item = NSMenuItem(title: title, action: #selector(dockSetOnboardingPace(_:)), keyEquivalent: "")
                item.representedObject = value
                item.state = speed == value ? .on : .off
                submenu.addItem(item)
            }
            submenu.addItem(.separator())
            let hour = defaults.object(forKey: OnboardingScene.hourOverrideKey) as? Int
            let scenes: [(String, Int?)] = [("Scene: Clock", nil), ("Morning", 8), ("Day", 13), ("Evening", 19), ("Night", 23)]
            for (title, value) in scenes {
                let item = NSMenuItem(title: title, action: #selector(dockSetOnboardingScene(_:)), keyEquivalent: "")
                item.representedObject = value ?? -1
                item.state = hour == value ? .on : .off
                submenu.addItem(item)
            }
            let item = NSMenuItem(title: "Onboarding Debug", action: nil, keyEquivalent: "")
            item.submenu = submenu
            return item
        }

        @objc private func dockSetOnboardingPace(_ sender: NSMenuItem) {
            guard let value = sender.representedObject as? Double else { return }
            UserDefaults.standard.set(value, forKey: OnboardingChoreography.speedKey)
        }

        @objc private func dockSetOnboardingScene(_ sender: NSMenuItem) {
            guard let value = sender.representedObject as? Int else { return }
            if value < 0 {
                UserDefaults.standard.removeObject(forKey: OnboardingScene.hourOverrideKey)
            } else {
                UserDefaults.standard.set(value, forKey: OnboardingScene.hourOverrideKey)
            }
        }

        /// Forget the seen flags of every cached announcement, force an
        /// immediate refetch (bypassing the launch/activation throttles),
        /// and run the normal eligibility/presentation path — including all
        /// onboarding/modal/active-work deferrals — so the debug run
        /// exercises the production coordination against the configured
        /// router (point `ai.osaurus.router.baseURL` at staging to test a
        /// draft campaign). Dismissing re-persists seen; pick this item
        /// again to test another pass.
        @objc private func dockResetAnnouncements() {
            Task { @MainActor [weak self] in
                let service = AnnouncementsService.shared
                service.resetForDebugTesting()
                await service.refreshIfDue(trigger: .debug)
                // Seen flags of slugs that only arrived with this fetch.
                service.resetForDebugTesting()
                guard let self else { return }
                self.debugReportAnnouncementDeferral(
                    self.presentAnnouncementIfEligible(), cached: service.announcements.count)
            }
        }

        /// The production presenter defers silently by design (the next
        /// activation rechecks). For the dock test item that reads as
        /// "nothing happened", so name the gate in a toast + log. The
        /// flags stay cleared, so fixing the blocker and picking the item
        /// again (or just re-activating the app) shows the dialog.
        private func debugReportAnnouncementDeferral(_ reason: String?, cached: Int) {
            guard let reason else { return }
            NSLog("[Announcements] dialog deferred: \(reason) (\(cached) cached)")
            ToastManager.shared.warning(
                "Announcement deferred",
                message: "\(reason) — \(cached) live on the router. Resolve it and pick the dock item again, or re-activate the app.",
                timeout: 8
            )
        }

        /// Clear the import prompt's seen flag and run the normal
        /// eligibility/presentation path — including the modal/alert
        /// deferrals — without requiring a fresh install or a full
        /// onboarding pass. Dismissing re-persists seen; pick this item
        /// again to test another pass.
        @objc private func dockResetImportHistoryPrompt() {
            ImportHistoryPromptGate.shared.resetForDebugTesting()
            presentImportHistoryPromptIfEligible()
        }
    #endif

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Defer termination so in-flight inference tasks and MLX GPU resources are
        // released before exit() triggers C++ static destructors.
        //
        // Issue #860: the previous version guarded the server shutdown on
        // `serverController.isRunning`. That flag can be false while the
        // underlying NIO `MultiThreadedEventLoopGroup` is still alive
        // (e.g. mid-partial-start, mid-shutdown, or Sparkle-triggered
        // quit racing against server cleanup). When the EL group is
        // still non-nil at `exit()`, NIO's destructor hits
        // `preconditionFailure("EventLoopGroup is still running")` —
        // EXC_BREAKPOINT at `NIO-ELT-3` as reported. `ensureShutdown()`
        // itself is a no-op if everything is already nil, so always
        // call it.
        //
        // We also always stop the sandbox (which in turn stops the
        // HostAPIBridgeServer) so its 2-thread EL group can't leak
        // past quit even when no sandbox container was started.
        //
        // Hang audit: the teardown below is a *bounded* best-effort chain,
        // ordered by what the OS can and cannot reclaim for us on exit.
        //
        //   Phase 0 (sync, instant): freeze every background dispatcher and
        //     audio engine so nothing schedules new LLM/DB/FS/GPU work mid-
        //     teardown.
        //   Phase 1 + 2 (must-not-orphan): cancel generations (ends SSE so
        //     NIO drains), SIGKILL live-exec jobs, kill MCP stdio runners,
        //     stop MCP servers, shut down NIO, stop the Linux VM, stop the
        //     bridge. The OS does NOT clean these up for us — leak them and
        //     we orphan child processes / a VM / a NIO group past quit.
        //   Phase 3 (abandonable): memory flush + MLX/GPU teardown. The OS
        //     reclaims RAM/GPU on exit, so if anything wedges here it is safe
        //     to abandon.
        //
        // Every step is wrapped in `runWithDeadline`. A global watchdog set
        // *above* the guaranteed-cleanup budget (phases 0–2) guarantees
        // `reply(true)` always fires; because it sits above that budget it
        // can only ever cut the abandonable phase-3 tail, never an orphan-
        // prone step.

        // Reentrancy guard: a second Cmd-Q, or a Sparkle-triggered relaunch
        // racing a user quit, must not spawn a duplicate teardown chain +
        // watchdog or double-call `NSApp.reply(...)`. Once we've started
        // terminating we stay terminating; the first chain (or the watchdog)
        // owns the single reply.
        if isTerminating {
            return .terminateLater
        }
        isTerminating = true
        // First choke point every intentional quit passes through (Cmd-Q,
        // status-panel Quit, onboarding quit, Sparkle relaunch). Later
        // markers on the same shutdown overwrite with a more specific reason.
        TerminationForensics.recordIntentionalExit(reason: "app-terminate")
        // Answer every parked approval/question before the server goes down,
        // so waiting callers get a denial instead of a dropped stream.
        AttentionCenter.shared.abandonAllBlocking()

        // Global watchdog: hard ceiling on the entire quit. Independent of
        // the ordered chain below, so it fires even if a step blocks the
        // chain's own continuations. 22s comfortably exceeds the sum of the
        // phase 0–2 (must-not-orphan) budgets (~18s), so a watchdog firing
        // can only ever cut the abandonable phase-3 MLX/memory tail.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(22 * 1_000_000_000))
            if !hasRepliedToTermination {
                log.error("Quit watchdog fired after 22s — forcing termination reply")
            }
            replyToTerminationOnce()
        }

        // Last-resort exit backstop, OFF the main thread. Every other safety
        // net here (the 22s watchdog above, the teardown chain, the bounded
        // flushes in `applicationWillTerminate`) runs on the main actor — so a
        // single synchronous call that wedges the main thread disables all of
        // them at once and the app hangs forever (0.22.11 factory-reset
        // report: journey stuck on "Quitting Osaurus" with MainThreadWatchdog
        // logging a blocked main thread for minutes). Once this method runs,
        // the quit is committed (`isTerminating` is never reset and the reply
        // is always `true`), and the normal path already ends in
        // `Darwin._exit(0)` — so hard-exiting from a GCD timer changes nothing
        // except guaranteeing the process actually dies. 45s comfortably
        // exceeds the 22s reply watchdog plus every bounded flush in
        // `applicationWillTerminate` (~10s), so it can only fire when the
        // main thread is truly stuck; a normal quit exits long before.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 45) {
            log.error(
                "Exit backstop fired 45s after termination began — main thread presumed stuck; forcing exit"
            )
            TerminationForensics.recordIntentionalExit(reason: "exit-backstop-45s")
            Darwin._exit(0)
        }

        Task { @MainActor in
            // ── Phase 0: freeze everything that can dispatch new work ──
            // All cheap + synchronous (cancel timers / tasks, stop FSEvents,
            // tear down audio taps), so no per-step deadline is needed.
            ChatWindowManager.shared.stopAllSessions()
            BackgroundTaskManager.shared.cancelAllTasks()
            RemoteProviderManager.shared.disconnectAll()

            ActivityTracker.shared.stop()
            SystemMonitorService.shared.stopMonitoring()
            EventManager.shared.stop()
            TaskStore.shared.flush()
            KnowledgeFolderWatcher.shared.stop()
            LocalModelsFolderWatcher.shared.stop()
            // Detach the sandbox registrar from the container status stream
            // BEFORE phase 2 stops the VM. Otherwise the `.running -> .stopped`
            // edge from `stopContainer` re-enters `registerTools`, which
            // treats a set-up sandbox as warm-restartable and re-acquires the
            // vmnet lease + re-boots the VM inside the quit window — the
            // relaunched app then finds the lease held by a live, exiting
            // owner (`vmnet_in_use`).
            SandboxToolRegistrar.shared.prepareForTermination()
            // Tell a relaunching Osaurus that this owner is on its way out,
            // so it waits for the VM teardown instead of failing.
            SandboxVMOwnershipLease.markCurrentOwnerQuitting()
            await runWithDeadline(seconds: 2) {
                await AgentChannelTransportSupervisor.shared.stop()
            }
            // MemoryConsolidator / StorageMaintenance are actors; their stop()
            // just cancels timers, so the actor hop is quick — bound it anyway
            // so a busy actor can't stall phase 0.
            await runWithDeadline(seconds: 2) {
                await MemoryConsolidator.shared.stop()
                await StorageMaintenance.shared.stop()
            }

            // Audio: stop the mic engine and TTS playback so neither runs
            // through the quit window. VAD teardown is async (engine stop on
            // a detached queue); bound it so a wedged engine can't stall us.
            TTSService.shared.stop()
            await runWithDeadline(seconds: 2) {
                await VADService.shared.stop()
            }
            if SpeechService.shared.isRecording {
                await runWithDeadline(seconds: 2) {
                    _ = await SpeechService.shared.stopStreamingTranscription(force: true)
                }
            }
            SpeechService.shared.unloadModel()

            // ── Phase 1: must-not-orphan — stop new GPU work + kill children ──
            // Cancel in-flight model generations first. This ends the SSE
            // producers that keep NIO child channels open, so the bounded
            // server shutdown in phase 2 can drain promptly. Buffers are NOT
            // freed here — `clearAll(quit:)` does that in phase 3.
            await runWithDeadline(seconds: 3) {
                await ModelRuntime.shared.cancelAllGenerations()
            }

            // Kill orphan-prone child processes: live exec jobs (background
            // `shell_run` / `sandbox_exec`) and MCP stdio runners, then MCP
            // servers. SIGKILL is effectively instant, so these budgets are
            // small.
            await runWithDeadline(seconds: 2) {
                await LiveExecRegistry.shared.terminateAll()
            }
            await runWithDeadline(seconds: 2) {
                await HarnessProcessRegistry.shared.terminateAll()
            }
            await runWithDeadline(seconds: 2) {
                await MCPProviderManager.shared.shutdownAllStdioRunners()
            }
            // ── Phase 2: must-not-orphan — network + VM teardown ──
            // ensureShutdown is idempotent when already clean. The NIO
            // graceful shutdown is itself bounded inside `stop(gracefully:
            // false)`; the outer deadline is a backstop.
            await runWithDeadline(seconds: 4) {
                await self.serverController.ensureShutdown()
            }
            await runWithDeadline(seconds: 3) {
                do {
                    try await SandboxManager.shared.stopContainer()
                } catch {
                    NSLog("[Osaurus] Sandbox stop failed: \(error)")
                }
            }
            // Belt-and-suspenders: if the sandbox was never provisioned,
            // `stopContainer` still stops the bridge, but if the bridge was
            // started through some other path we want its EL group torn down
            // regardless.
            await runWithDeadline(seconds: 2) {
                await HostAPIBridgeServer.shared.stop()
            }

            // ── Phase 3: abandonable — OS reclaims RAM/GPU on exit ──
            // Drain debounced memory sessions before MLX teardown so the user
            // doesn't lose pending signals to the 60s debounce race. Bounded
            // internally (5s) and here (belt + braces).
            await runWithDeadline(seconds: 6) {
                await MemoryService.shared.flushAllPending(timeoutSeconds: 5)
            }
            // Free MLX / GPU buffers. `quit: true` caps the lease drain, skips
            // the cooperative cold-load join, and refuses to free buffers a
            // stuck lease still references (UAF guard) so a wedged generation
            // can't hang exit or crash the Metal teardown.
            await runWithDeadline(seconds: 6) {
                await ModelRuntime.shared.clearAll(quit: true)
            }

            replyToTerminationOnce()
        }
        return .terminateLater
    }

    /// Tracks whether a termination teardown is already in flight. Set once on
    /// the first `applicationShouldTerminate` and never reset — a second quit
    /// (Cmd-Q spam, Sparkle relaunch racing a user quit) returns
    /// `.terminateLater` without spawning a duplicate teardown chain/watchdog.
    /// `@MainActor`-isolated, so no lock is needed.
    private var isTerminating = false

    /// Guards `recoverFromSafeMode` so a flurry of `/health` hits can't start
    /// the skipped subsystems more than once.
    private var hasRecoveredFromSafeMode = false

    /// Tracks whether the termination reply has already been sent so the
    /// ordered teardown chain and the global quit watchdog can race to call
    /// `reply(true)` without double-replying. `@MainActor`-isolated, so the
    /// two `@MainActor` tasks accessing it are serialized — no lock needed.
    private var hasRepliedToTermination = false

    /// Send `NSApp.reply(toApplicationShouldTerminate: true)` exactly once.
    /// Idempotent: whichever of the teardown chain or the watchdog reaches
    /// this first wins; subsequent calls are no-ops.
    @MainActor
    private func replyToTerminationOnce() {
        guard !hasRepliedToTermination else { return }
        hasRepliedToTermination = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    public func applicationWillTerminate(_ notification: Notification) {
        NSLog("Osaurus server app terminating")
        if ChatWindowManager.shared.isShowingHome { HomeLastVisitStore.record() }
        ChatDraftStore.shared.persistForQuit(openSessions: ChatWindowManager.shared.allLiveTabSessions)
        PluginRepositoryService.shared.stopBackgroundRefresh()
        ToastWindowController.shared.teardown()
        // Detach live browser WebViews and close their windows so WebKit's
        // networking XPC processes wind down before `_exit` (stored profiles
        // and the session catalog survive for the next run).
        BrowserSessionManager.shared.shutdownAll()
        SharedConfigurationService.shared.remove()
        SharedConfigurationService.shared.flushPendingWork()
        // Drain the background writers so edits made right before quit aren't
        // lost when `_exit` skips their pending writes: the coalescing config
        // stores (tools / Computer Use policy / sandbox / delegation), the
        // provider/tool files behind ConfigDiskWriter, and the Keychain serial
        // write queue. Each drain is individually bounded, but they used to
        // run back to back on the main thread — up to ~13s of serial waits on
        // a slow disk, well past the app-hang watchdog. Fan them out and wait
        // once: every flush blocks on its own queue's semaphore, so they
        // drain concurrently and the quit pays only the slowest one, capped
        // by the group deadline below.
        //
        // Aptabase rides along: it batches analytics in memory and its own
        // `willTerminate` flush is async, which `_exit(0)` would skip.
        // `prepareQuitFlush` reads the consent gates on main and hands back the
        // blocking send-and-wait for a worker thread while the group waits.
        //
        // Budgets: the two 3.0s-default drains (Keychain, ConfigDiskWriter)
        // get an explicit sub-cap so they can finish inside the group deadline
        // — a slow securityd write that lands at 2.4s must still be honored,
        // not cut off by `_exit`. The deadline itself stays under the 3.0s
        // app-hang watchdog so a timed-out flush isn't filed as a hang. No-op unless telemetry is consented.
        let flushGroup = DispatchGroup()
        let flushWorkers = DispatchQueue.global(qos: .userInitiated)
        let retainedTabs = BackgroundTaskManager.shared
        var flushes: [@Sendable () -> Void] = [
            {
                if !retainedTabs.flushRetainedTabWrites(timeout: 2.5) {
                    NSLog("Osaurus retained Activity tab flush timed out; writes may still be pending")
                }
            },
            { ToolConfigurationStore.flushPendingWrites() },
            { ComputerUsePolicyStore.flushPendingWrites() },
            { SandboxConfigurationStore.flushPendingWrites() },
            { SubagentConfigurationStore.flushPendingWrites() },
            { ConfigDiskWriter.flushPendingWrites(timeout: 2.5) },
            { WorkflowDraftStore.flushPendingWrites(timeout: 2.5) },
            { WorkflowRunStore.flushPendingWrites(timeout: 2.5) },
            { HostContinuationInbox.Store.flushSync(timeout: 2.5) },
            { Keychain.flushPendingWrites(timeout: 2.5) },
            {
                try? SyncConversationStore.shared.performWrite { SyncAgentDirectory.writePresence(.quitting, core: $0) }
                SyncConversationStore.shared.drain(timeout: 1.5)
                SyncService.shared.close()
            },
        ]
        if let telemetryFlush = TelemetryService.shared.prepareQuitFlush() {
            flushes.append(telemetryFlush)
        }
        for flush in flushes {
            flushGroup.enter()
            flushWorkers.async {
                flush()
                flushGroup.leave()
            }
        }
        if flushGroup.wait(timeout: .now() + 2.8) == .timedOut {
            NSLog("Osaurus quit flush timed out; exiting with writes possibly pending")
        }

        // Hard-exit without running `atexit`/C++ static destructors.
        // AppKit's `terminate:` would otherwise call `exit()`, which runs
        // `__cxa_finalize_ranges` on the main thread and tears down MLX/Metal's
        // global compute-pipeline cache. If any thread still touches GPU state
        // during that teardown — an abandoned generation we cancelled but
        // couldn't join (see `clearAll(quit:)`'s stuck-lease path), or live
        // Network/QUIC work — the dealloc races it into a use-after-free
        // SIGSEGV that macOS reports as a crash on quit. `_exit` skips all of
        // that: the kernel reclaims the address space and GPU resources
        // atomically, so no in-flight thread can lose its objects mid-call.
        TerminationForensics.recordIntentionalExit(reason: "quit-complete")
        Darwin._exit(0)
    }

    // MARK: Status Item / Menu

    /// Which corner of the status-bar button a status dot is pinned to.
    /// The activity (server-busy) indicator sits at `.bottomTrailing`; the
    /// VAD indicator sits at `.topTrailing`. Both use a 3 pt inset.
    private enum StatusDotCorner {
        case bottomTrailing
        case topTrailing
    }

    /// Each dot's horizontal pin, measured from the button's leading edge so
    /// a dot stays on the glyph when the waiting count widens the button.
    private var statusDotTrailingConstraints: [NSLayoutConstraint] = []
    private var statusButtonFrameObserver: NSObjectProtocol?

    /// Tabular digits in the menu bar's own size, so the count doesn't
    /// jitter as it changes.
    private static let statusCountFont = NSFont.monospacedDigitSystemFont(
        ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)

    /// Builds the menu-bar status item (icon, tooltip, click target) and
    /// installs the two indicator dots. Idempotent at call-site only: this
    /// is called exactly once from `applicationDidFinishLaunching`.
    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let image = NSImage(named: "osaurus") {
                image.size = NSSize(width: 18, height: 18)
                image.isTemplate = true
                button.image = image
            } else {
                button.title = "Osaurus"
            }
            button.toolTip = L("Osaurus Server")
            button.target = self
            button.action = #selector(togglePopover(_:))

            // Green blinking dot — server is generating.
            activityDot = makeStatusDot(in: button, status: .success, corner: .bottomTrailing)

            // Blue/red pulse — VAD listening / error.
            vadDot = makeStatusDot(in: button, status: .info, corner: .topTrailing)

            // The status bar resizes the button after its count changes.
            button.postsFrameChangedNotifications = true
            statusButtonFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: button, queue: .main
            ) { [weak self, weak button] _ in
                MainActor.assumeIsolated {
                    guard let self, let button else { return }
                    self.pinStatusDots(in: button)
                }
            }
        }
        statusItem = item
        updateStatusItemAndMenu()
    }

    /// Status ink for the menu-bar dots. The menu bar follows the system
    /// appearance, not the app theme, so the built-in library seed for the
    /// view's effective appearance supplies the color.
    private static func menuBarInk(_ kind: ThemeStatusKind, for view: NSView) -> CGColor {
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let set = (dark ? ThemeSemanticColors.darkDefaults : ThemeSemanticColors.lightDefaults).status[kind]
        return NSColor(Color(themeHex: set.ink ?? set.foreground)).cgColor
    }

    /// Creates a 7x7 circular overlay view anchored to one corner of `button`.
    /// The view starts hidden; callers toggle visibility + animation in
    /// `updateStatusItemAndMenu`.
    private func makeStatusDot(
        in button: NSStatusBarButton,
        status: ThemeStatusKind,
        corner: StatusDotCorner
    ) -> NSView {
        let dot = NSView()
        dot.wantsLayer = true
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.isHidden = true
        button.addSubview(dot)

        // Constants chosen to fit comfortably inside the menu-bar icon's
        // safe area without clipping at any system text size.
        let inset: CGFloat = 3
        let side: CGFloat = 7

        // Placed by `pinStatusDots` once the button has laid out its image.
        let trailing = dot.trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: 0)
        statusDotTrailingConstraints.append(trailing)
        var constraints: [NSLayoutConstraint] = [
            trailing,
            dot.widthAnchor.constraint(equalToConstant: side),
            dot.heightAnchor.constraint(equalToConstant: side),
        ]
        switch corner {
        case .bottomTrailing:
            constraints.append(dot.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -inset))
        case .topTrailing:
            constraints.append(dot.topAnchor.constraint(equalTo: button.topAnchor, constant: inset))
        }
        NSLayoutConstraint.activate(constraints)

        if let layer = dot.layer {
            layer.backgroundColor = Self.menuBarInk(status, for: button)
            layer.cornerRadius = side / 2
            layer.borderWidth = 1
            layer.borderColor = FixedPalette.onMediaNS.withAlphaComponent(0.9).cgColor
        }
        return dot
    }

    /// Keeps the dots on the glyph's trailing corner: a waiting count after
    /// the glyph widens the button, and pinning to the button's trailing
    /// edge would put the dots over the number.
    private func pinStatusDots(in button: NSStatusBarButton) {
        button.layoutSubtreeIfNeeded()
        guard let imageRect = button.cell?.imageRect(forBounds: button.bounds), imageRect.width > 0 else { return }
        // The dots overhang the glyph's edge by a point, where the 3 pt
        // inset from an image-only button's edge put them.
        let trailing = imageRect.maxX + 1
        for constraint in statusDotTrailingConstraints where constraint.constant != trailing {
            constraint.constant = trailing
        }
    }

    private func setupObservers() {
        cancellables.removeAll()
        serverController.$serverHealth
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleStatusItemUpdate()
            }
            .store(in: &cancellables)
        serverController.$isRunning
            .receive(on: RunLoop.main)
            .sink { [weak self] isRunning in
                self?.scheduleStatusItemUpdate()
                if isRunning {
                    self?.completeFirstSuccessfulServerStart()
                }
            }
            .store(in: &cancellables)
        serverController.$configuration
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleStatusItemUpdate()
            }
            .store(in: &cancellables)

        serverController.$activeRequestCount
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleStatusItemUpdate()
            }
            .store(in: &cancellables)

        // Observe VAD service state for menu bar indicator
        VADService.shared.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleStatusItemUpdate()
            }
            .store(in: &cancellables)

        // Requests waiting on the owner: the count beside the icon.
        AttentionCenter.shared.$pending
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleStatusItemUpdate()
            }
            .store(in: &cancellables)

        // Publish shared configuration on state/config/address changes
        Publishers.CombineLatest3(
            serverController.$serverHealth,
            serverController.$configuration,
            serverController.$localNetworkAddress
        )
        .receive(on: RunLoop.main)
        .sink { health, config, address in
            SharedConfigurationService.shared.update(
                health: health,
                configuration: config,
                localAddress: address
            )
        }
        .store(in: &cancellables)
    }

    @MainActor
    private func completeFirstSuccessfulServerStart() {
        guard serverController.isRunning else { return }
        guard !hasCompletedFirstServerStartWork else { return }
        hasCompletedFirstServerStartWork = true

        LaunchGuard.markStartupComplete()
        // The unified prewarm builds the picker with whatever is currently
        // available; once remote providers finish connecting below they post
        // .remoteProviderModelsChanged and the cache rebuilds automatically.
        // Keep this after server bind so very large local bundles cannot
        // block `/health` and API startup while their config is inspected.
        ModelPickerItemCache.shared.prewarm()
        if shouldLoadPluginsAfterFirstServerStart {
            // Keep plugin and repository work off the initial bind path;
            // crashes here are handled by the plugin loading marker.
            Task { @MainActor in
                await PluginManager.shared.ensurePromptCatalogReady()
            }
            PluginRepositoryService.shared.startBackgroundRefresh()
        }
    }

    /// Coalesces the status-item refresh to one pass per runloop turn. Five
    /// publishers funnel into it, and `$activeRequestCount` alone can fire
    /// several times in a single turn under request churn — each pass detaches
    /// the menu, re-sets the button image, and rebuilds the tooltip, which is
    /// enough WindowServer traffic to stall main when the machine is already
    /// slow. The flag resets before the update runs, so a publish that lands
    /// during the update still schedules a fresh pass and no state is missed.
    private var statusItemUpdateScheduled = false

    private func scheduleStatusItemUpdate() {
        guard !statusItemUpdateScheduled else { return }
        statusItemUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusItemUpdateScheduled = false
            self.updateStatusItemAndMenu()
        }
    }

    private func updateStatusItemAndMenu() {
        guard let statusItem else { return }
        // Ensure no NSMenu is attached so button action is triggered
        statusItem.menu = nil
        if let button = statusItem.button {
            // Update status bar icon
            if let image = NSImage(named: "osaurus") {
                image.size = NSSize(width: 18, height: 18)
                image.isTemplate = true
                button.image = image
            }
            // Requests waiting on the owner, beside the glyph.
            let waitingCount = ApprovalPresentation.waiting(in: .shared).count
            let countText = ApprovalPresentation.countText(waitingCount)
            if button.title != (countText ?? "") {
                button.font = Self.statusCountFont
                button.title = countText ?? ""
                button.imagePosition = countText == nil ? .imageOnly : .imageLeading
            }
            pinStatusDots(in: button)
            // Toggle green blinking dot overlay
            let isGenerating = serverController.activeRequestCount > 0
            if let dot = activityDot {
                if isGenerating {
                    dot.isHidden = false
                    if let layer = dot.layer, layer.animation(forKey: "blink") == nil {
                        let anim = CABasicAnimation(keyPath: "opacity")
                        anim.fromValue = 1.0
                        anim.toValue = 0.2
                        anim.duration = 0.8
                        anim.autoreverses = true
                        anim.repeatCount = .infinity
                        layer.add(anim, forKey: "blink")
                    }
                } else {
                    if let layer = dot.layer {
                        layer.removeAnimation(forKey: "blink")
                    }
                    dot.isHidden = true
                }
            }
            var tooltip: String
            switch serverController.serverHealth {
            case .stopped:
                tooltip =
                    serverController.isRestarting ? "Osaurus — Restarting…" : "Osaurus — Ready to start"
            case .starting:
                tooltip = "Osaurus — Starting…"
            case .restarting:
                tooltip = "Osaurus — Restarting…"
            case .running:
                tooltip = "Osaurus — Running on port \(serverController.port)"
            case .stopping:
                tooltip = "Osaurus — Stopping…"
            case .error(let message):
                tooltip = "Osaurus — Error: \(message)"
            }
            if serverController.activeRequestCount > 0 {
                tooltip += " — Generating…"
            }
            if waitingCount > 0 {
                tooltip += " — " + String(format: L("%lld waiting on you"), waitingCount)
            }
            button.setAccessibilityLabel(
                waitingCount > 0 ? String(format: L("Osaurus, %lld waiting on you"), waitingCount) : L("Osaurus")
            )

            // Update VAD status dot
            let vadState = VADService.shared.state
            if let vDot = vadDot {
                switch vadState {
                case .listening:
                    vDot.isHidden = false
                    if let layer = vDot.layer {
                        layer.backgroundColor = Self.menuBarInk(.info, for: vDot)
                        // Add pulse animation for listening state
                        if layer.animation(forKey: "vadPulse") == nil {
                            let anim = CABasicAnimation(keyPath: "opacity")
                            anim.fromValue = 1.0
                            anim.toValue = 0.4
                            anim.duration = 1.2
                            anim.autoreverses = true
                            anim.repeatCount = .infinity
                            layer.add(anim, forKey: "vadPulse")
                        }
                    }
                    tooltip += " — Voice: Listening"

                case .error:
                    vDot.isHidden = false
                    if let layer = vDot.layer {
                        layer.backgroundColor = Self.menuBarInk(.error, for: vDot)
                        layer.removeAnimation(forKey: "vadPulse")
                    }
                    tooltip += " — Voice: Error"

                default:
                    if let layer = vDot.layer {
                        layer.removeAnimation(forKey: "vadPulse")
                    }
                    vDot.isHidden = true
                }
            }

            // Advertise MCP HTTP endpoints on the same port
            tooltip += " — MCP: /mcp/*"
            button.toolTip = tooltip
        }
    }

    // MARK: - Actions

    /// Warm the SwiftUI metadata for the menu-bar popover's content view.
    /// `showPopover` builds a fresh hosting controller per open, and the first
    /// realization of the panel's view graph can stall the main thread for
    /// seconds on slower machines — right under the user's click on the status
    /// item. A throwaway controller realizes it once during the launch settle;
    /// it's never attached to a window, so `onAppear`/`task` don't fire.
    /// True when the machine is in a state where a speculative, synchronous
    /// SwiftUI realization is likely to stall the main thread long enough to
    /// trip the app-hang watchdog: low power mode (CPU is clamped) or serious
    /// thermal throttling. Used to skip the launch prewarms in those cases.
    static var isUnderResourcePressure: Bool {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return true }
        switch info.thermalState {
        case .serious, .critical: return true
        default: break
        }
        // Memory-starved machines hit the same multi-second SwiftUI
        // realizations the low-power/thermal guards exist for — the launch
        // prewarms hung in production on devices with ~200MB free that were
        // neither. Available here counts free + inactive + speculative +
        // purgeable, so a healthy machine with a big file cache still
        // prewarms as before.
        return ChatResidencyHandoff.availableMemoryBytes() < 2 * 1024 * 1024 * 1024
    }

    @MainActor func prewarmStatusPanel() {
        guard popover == nil else { return }
        let root = MenuBarPanelView()
            .environmentObject(serverController)
            .environment(\.theme, ThemeManager.shared.currentTheme)
        let host = NSHostingController(rootView: root)
        host.view.layoutSubtreeIfNeeded()
        print("[AppDelegate] Prewarmed status panel")
    }

    @objc private func togglePopover(_ sender: Any?) {
        if let popover, popover.isShown {
            popover.performClose(sender)
            return
        }
        showPopover()
    }

    // Expose a method to show the popover programmatically (e.g., for Cmd+,)
    public func showPopover() {
        // Onboarding is a mandatory first step (matches the reopen path). A
        // silently launched fresh install lands here via the status item or
        // the CLI `ui` command with onboarding never presented; without this
        // the user reaches chat with no model/agent configured.
        if OnboardingService.shared.shouldShowOnboarding {
            showOnboardingWindow()
            return
        }
        guard let statusButton = statusItem?.button else { return }
        if let popover, popover.isShown {
            // Already visible; bring app to front
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // A popover that never made it on screen (its status item was hidden
        // behind the notch) gets no didClose; retire it so its panel stops
        // following the inbox.
        if let stale = self.popover {
            stale.close()
            stale.contentViewController = nil
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let themeManager = ThemeManager.shared
        let panel = MenuBarPanelView()
            .environmentObject(serverController)
            .environment(\.theme, themeManager.currentTheme)

        // The popover follows the panel's height as requests come and go.
        let host = NSHostingController(rootView: panel)
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        self.popover = popover

        popover.show(relativeTo: statusButton.bounds, of: statusButton, preferredEdge: .minY)

        // ensure popover window can join all spaces and appear over full screen apps
        if let popoverWindow = popover.contentViewController?.view.window {
            popoverWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            if #available(macOS 26.0, *) {
                // Key the popover's own window instead of activating the app:
                // `NSApp.activate` while another app owns a full-screen space
                // deactivates that app, the auto-revealed menu bar retracts, and
                // the transient popover closes with it.
                popoverWindow.makeKey()
            }
        }

        // Close the popover when the user clicks in another app or on the
        // desktop. Global monitors only fire for events delivered to other
        // applications, so clicks on the status item and our own windows are
        // left to the status item action and the popover's transient behavior.
        popoverDismissMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            self?.popover?.performClose(nil)
        }

        if #available(macOS 26.0, *) {
            // Tahoe: keying the popover window above is enough, and activating
            // here would close the popover over full-screen apps (see comment
            // above).
        } else {
            // Sequoia and earlier: restore the pre-full-screen-fix activation.
            // Without it the app is never active, later cooperative
            // `NSApp.activate()` calls are no-ops under Sequoia's stricter
            // rules, and windows opened from the popover (settings, chat)
            // never come to the front.
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: - NSPopoverDelegate

    public func popoverDidClose(_ notification: Notification) {
        log.debug("Popover closed, posting chatViewClosed notification")

        // Tear down the outside-click monitor regardless of how the popover
        // was closed (status item, transient click, or this monitor itself).
        if let monitor = popoverDismissMonitor {
            NSEvent.removeMonitor(monitor)
            popoverDismissMonitor = nil
        }

        // The panel sizes its popover to fit, so a closed popover must not
        // keep a live panel: inbox changes would resize a window that is gone.
        if let closed = notification.object as? NSPopover {
            closed.contentViewController = nil
            if closed === popover { popover = nil }
        }

        // Post notification so VAD can resume
        NotificationCenter.default.post(name: .chatViewClosed, object: nil)

        if let action = pendingPopoverAction {
            pendingPopoverAction = nil
            Task { @MainActor in
                action()
            }
        }
    }

}

// MARK: - Distributed Control (Local Only)
extension AppDelegate {
    fileprivate static let controlToolsReloadNotification = Notification.Name(
        "com.dinoki.osaurus.control.toolsReload"
    )
    static let controlModelsReloadNotification = Notification.Name(
        "com.dinoki.osaurus.control.modelsReload"
    )
    fileprivate static let controlServeNotification = Notification.Name(
        "com.dinoki.osaurus.control.serve"
    )
    fileprivate static let controlStopNotification = Notification.Name(
        "com.dinoki.osaurus.control.stop"
    )
    fileprivate static let controlShowUINotification = Notification.Name(
        "com.dinoki.osaurus.control.ui"
    )

    private func setupControlNotifications() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(
            self,
            selector: #selector(handleServeCommand(_:)),
            name: Self.controlServeNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleStopCommand(_:)),
            name: Self.controlStopNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleShowUICommand(_:)),
            name: Self.controlShowUINotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleToolsReloadCommand(_:)),
            name: Self.controlToolsReloadNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleModelsReloadCommand(_:)),
            name: Self.controlModelsReloadNotification,
            object: nil
        )
    }

    private func setupSafeModeRecovery() {
        NotificationCenter.default.addObserver(
            forName: .safeModeRecoveryRequested,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let rawFeatures = note.userInfo?["recoveredFeatures"] as? Int ?? 0
            Task { @MainActor in
                let recoveredFeatures = LaunchGuard.Feature(rawValue: rawFeatures)
                self?.recoverFromSafeMode(recoveredFeatures: recoveredFeatures)
            }
        }
    }

    /// Bring subsystems skipped by a degraded launch online after the running
    /// app proved healthy via `/health`. Idempotent and only ever runs once.
    @MainActor
    private func recoverFromSafeMode(recoveredFeatures: LaunchGuard.Feature) {
        guard !recoveredFeatures.isEmpty else { return }
        guard !hasRecoveredFromSafeMode else { return }
        guard !keychainDisabledTestMode else { return }
        hasRecoveredFromSafeMode = true
        log.warning("Safe-mode recovery: starting previously skipped subsystems after clean /health")

        if recoveredFeatures.contains(.plugins) {
            Task { @MainActor in
                await PluginManager.shared.loadAll()
            }
            PluginRepositoryService.shared.startBackgroundRefresh()
        }

        if recoveredFeatures.contains(.sandbox) {
            SandboxToolRegistrar.shared.start()
        }

        if recoveredFeatures.contains(.distillation) {
            Task { @MainActor [weak self] in
                await self?.launchEmbeddingInitTask?.value
                if MemoryDatabase.shared.isOpen {
                    await MemoryConsolidator.shared.start()
                }
            }
        }

        if recoveredFeatures.contains(.autoModelLoad), Self.vadNeedsSpeechAtLaunch() {
            Task { @MainActor in
                await SpeechService.shared.autoLoadIfNeeded()
            }
        }
    }

    /// What an `osaurus serve` notification asks for. A missing `expose`
    /// key means "leave Expose to Network as saved"; only `--expose` and
    /// `--no-expose` change it.
    struct CLIServeRequest: Equatable {
        var port: Int?
        var expose: Bool?

        init(port: Int? = nil, expose: Bool? = nil) {
            self.port = port
            self.expose = expose
        }

        init(userInfo: [AnyHashable: Any]?) {
            let info = userInfo ?? [:]
            if let p = info["port"] as? Int {
                port = p
            } else if let s = info["port"] as? String, let p = Int(s) {
                port = p
            }
            if let e = info["expose"] as? Bool {
                expose = e
            } else if let s = info["expose"] as? String {
                switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "1", "true", "yes", "y": expose = true
                case "0", "false", "no", "n": expose = false
                default: expose = nil
                }
            }
        }
    }

    @objc private func handleServeCommand(_ note: Notification) {
        let request = CLIServeRequest(userInfo: note.userInfo)
        let targetPort = request.port ?? serverController.configuration.port
        guard (1 ..< 65536).contains(targetPort) else { return }

        var settings = serverController.runtimeSettings
        settings.network.port = targetPort
        if let expose = request.expose {
            settings.network.host = expose ? "0.0.0.0" : "127.0.0.1"
        }
        let changed =
            targetPort != serverController.configuration.port
            || request.expose.map { $0 != serverController.configuration.exposeToNetwork } == true

        Task { @MainActor in
            // Saves both stores and restarts a running server when the
            // port or exposure changed.
            if changed { await serverController.saveRuntimeSettings(settings) }
            await serverController.startServer()
        }
    }

    @objc private func handleStopCommand(_ note: Notification) {
        Task { @MainActor in
            await serverController.stopServer()
        }
    }

    @objc private func handleShowUICommand(_ note: Notification) {
        Task { @MainActor in
            self.showPopover()
        }
    }

    @objc private func handleToolsReloadCommand(_ note: Notification) {
        Task { @MainActor in
            await PluginManager.shared.loadAll(forceReload: true)
        }
    }

    @objc private func handleModelsReloadCommand(_ note: Notification) {
        Task { @MainActor in
            Self.reloadLocalModelsAfterCLIInstall()
        }
    }

    /// Local process notification only: no HTTP server or access key required.
    static func reloadLocalModelsAfterCLIInstall(
        invalidateCache: () -> Void = { ModelManager.invalidateLocalModelsCache() },
        notifications: NotificationCenter = .default
    ) {
        invalidateCache()
        notifications.post(name: .localModelsChanged, object: nil)
    }
}

// MARK: Deep Link Handling
extension AppDelegate {
    @discardableResult
    func applyChatHotkey(_ hotkey: Hotkey?) -> Bool {
        HotKeyManager.shared.register(hotkey: hotkey) { [weak self] in
            Task { @MainActor in
                // if opening (about to be shown), and clipboard monitoring is enabled, trigger a selection grab before showing Osaurus
                // to capture content from the currently active application.
                // Read at press time: Settings and osaurus_config change the
                // switch without re-registering the hotkey.
                if !ChatWindowManager.shared.hasVisibleWindows
                    && ChatConfigurationStore.load().enableClipboardMonitoring
                {
                    // start grabbing selection in the background before we take focus
                    Task {
                        _ = await ClipboardService.shared.grabSelection()
                    }
                    // small yield to allow Cmd+C to be posted before toggle takes focus
                    // 50ms
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }

                self?.toggleChatOverlay()
            }
        }
    }
    fileprivate func handleDeepLink(_ url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        switch scheme {
        case "osaurus":
            handleOsaurusDeepLink(url)
        case "huggingface":
            handleHuggingFaceDeepLink(url)
        default:
            return
        }
    }

    /// `osaurus://<addr>?pair=<base64url(invite)>` — incoming agent share link.
    /// `osaurus://plugins-install?tool=<plugin_id>` — open Plugins tab on a plugin's detail page.
    /// `osaurus://themes-install?hash=<sha256>` — retired theme share link; opens General → Themes.
    /// `osaurus://templates-import?url=<registry template URL>` — download a workflow from the
    /// store registry (no other host) and open its import review.
    /// `osaurus://home` — Home: what needs you, and what your workflows did.
    /// `osaurus://spaces/<id>` — one of the person's Spaces (Home when it is gone).
    /// `osaurus://workflows[/<tab>[/<workspace id>]]` — the Workflows window on a tab
    /// (`osaurus://workflows/workspaces` for what your workspaces share).
    /// `osaurus://chats/all[?agent=<agent id>]` — the All chats page, optionally
    /// filtered to one agent.
    /// `osaurus://workspaces/activate?code=<code>` — activate a Workspaces subscription purchased on osaurus.ai.
    /// `osaurus://workspaces/join?code=<code>` — join a workspace through an invite link.
    /// (`osaurus://teams/...` is the pre-rename host and is still routed to Workspaces.)
    /// `osaurus://settings?tab=<tab>` — open Settings on a tab
    /// (used by the in-chat osaurus_config result card's "Open in Settings"
    /// links for rows the user must finish by hand).
    /// `osaurus://open_from_hf?model=<org/repo>[&file=<path>]` — the link
    /// Hugging Face's "Use this model" menu generates for Osaurus; same
    /// handling as `huggingface://?model=…` (see `HuggingFaceModelDeepLink`).
    /// `osaurus://auth/authorize?client_id=…&redirect_uri=…&state=…&nonce=…` —
    /// "Log in with Osaurus" from a first-party website (see `LoginWithOsaurusService`).
    func handleOsaurusDeepLink(_ url: URL) {
        if HuggingFaceModelDeepLink.matches(url) {
            handleHuggingFaceDeepLink(url)
            return
        }

        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)

            if url.host?.lowercased() == "plugins-install" {
                handlePluginsInstallDeepLink(url)
                return
            }

            if let board = SpacesNavigation.board(from: url) {
                ChatWindowManager.shared.showHomeSurface(board: board)
                return
            }

            if let destination = ChatWindowState.WorkflowsDestination(url: url) {
                ChatWindowManager.shared.showWorkflowsSurface(destination: destination)
                return
            }

            if let request = AllChatsRequest(url: url) {
                ChatWindowManager.shared.showAllChats(request)
                return
            }

            if url.host?.lowercased() == TemplateImportRouter.deepLinkHost {
                TemplateImportRouter.handleDeepLink(url)
                return
            }

            if url.host?.lowercased() == "settings" {
                let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?
                    .first(where: { $0.name.lowercased() == "tab" })?.value ?? ""
                ManagementStateManager.shared.requestLegacySubTab(for: raw)
                showManagementWindow(initialTab: ManagementTab.resolved(from: raw))
                return
            }

            if url.host?.lowercased() == "themes-install" {
                ManagementStateManager.shared.generalSubPageRequest = GeneralSubPage.themes.rawValue
                showManagementWindow(initialTab: .settings)
                return
            }

            if WorkspacesDeepLinkRouter.claims(url) {
                showManagementWindow(initialTab: .workspaces)
                _ = WorkspacesDeepLinkRouter.handle(url)
                return
            }

            // Claimed even when malformed so `auth` is never read as a
            // pairing address below.
            if LoginWithOsaurusRequest.claims(url) {
                await LoginWithOsaurusService.shared.handle(url)
                return
            }

            // default: pairing. bring Settings forward as the anchor
            // the approval is presented as its own NSPanel via PairingPromptService
            showManagementWindow(initialTab: .agents)
            _ = PairingDeepLinkRouter.handle(url)
        }
    }

    @MainActor
    fileprivate func handlePluginsInstallDeepLink(_ url: URL) {
        // The standalone Plugins section was retired; native plugins now live
        // under Tools → Native Plugins, so route plugin-install deep links
        // there.
        ManagementStateManager.shared.pendingToolsSubTab = ToolsTab.nativePlugins.rawValue
        showManagementWindow(initialTab: .tools)
    }

    /// `huggingface://?model=<org/repo>[&file=<path>]` and
    /// `osaurus://open_from_hf?model=<org/repo>[&file=<path>]` — open the
    /// Model Manager on that repository after checking it is MLX-compatible.
    fileprivate func handleHuggingFaceDeepLink(_ url: URL) {
        guard let link = HuggingFaceModelDeepLink.parse(url) else {
            // No model id provided; ignore silently
            return
        }
        let modelId = link.modelId
        let file = link.file

        // Resolve to ensure it appears in the UI; enforce MLX-only via metadata
        Task { @MainActor in
            let resolution = await ModelManager.shared.resolveModelForDeepLink(byRepoId: modelId)
            if case .image = resolution {
                ManagementStateManager.shared.imageGenerationSubTabRequest = ImageGenerationTab.models.rawValue
                showManagementWindow(initialTab: .imageGeneration)
                return
            }
            // The Models tab is reached through shared state. The requests
            // are set after the Settings call so a freshly mounted view
            // replays them and a mounted one receives them as changes.
            if case .model = resolution {
                showManagementWindow(initialTab: .models)
                let state = ManagementStateManager.shared
                state.pendingModelDeepLink = .init(modelId: modelId, file: file)
                // Linked model's detail sheet (and its Download button) up.
                state.pendingModelDetailId = modelId
                return
            }

            guard HuggingFaceDeepLinkAlert.present(resolution, modelId: modelId) == .addToken else { return }
            showManagementWindow(initialTab: .models)
            let state = ManagementStateManager.shared
            state.pendingModelDeepLink = .init(modelId: modelId, file: file)
            state.pendingDeepLinkRetryModelId = modelId
            state.pendingHuggingFaceTokenPrompt = true
        }
    }
}

// MARK: - Popover Helper
extension AppDelegate {
    @MainActor private func closePopoverAndPerform(_ action: @escaping @MainActor () -> Void) {
        if let pop = popover, pop.isShown {
            self.pendingPopoverAction = action
            pop.performClose(nil)
        } else {
            action()
        }
    }

    /// Runs `action` once the menu-bar popover has closed, so a window it
    /// brings forward doesn't open underneath the popover.
    @MainActor func performFromMenuBar(_ action: @escaping @MainActor () -> Void) {
        closePopoverAndPerform(action)
    }

    /// Brings the last chat window forward, or opens one when none exists.
    @MainActor func showChatWindowFromMenuBar() {
        closePopoverAndPerform { [weak self] in
            let manager = ChatWindowManager.shared
            if let id = manager.lastFocusedWindowId ?? manager.windows.keys.first {
                manager.showWindow(id: id)
            } else {
                manager.createWindow()
            }
            self?.chatOverlayDidShow()
        }
    }
}

// MARK: - Chat Overlay Window
extension AppDelegate {
    @MainActor private func toggleChatOverlay() {
        closePopoverAndPerform {
            // Use ChatWindowManager for multi-window support
            ChatWindowManager.shared.toggleLastFocused()

            if ChatWindowManager.shared.hasVisibleWindows {
                // start clipboard monitoring and do an immediate check
                ClipboardService.shared.startMonitoring()
                ClipboardService.shared.checkPasteboard()

                // Pause VAD when chat window is shown (like when VAD detects a agent)
                // This allows voice input to work without competing for the microphone
                Task {
                    await VADService.shared.pause()
                }
                NotificationCenter.default.post(name: .chatOverlayActivated, object: nil)
            } else {
                // stop clipboard monitoring when overlay is hidden to save battery
                ClipboardService.shared.stopMonitoring()
            }
        }
    }

    /// Start a new chat: opens a tab in the existing chat window when one
    /// exists (menu bar "Ask AI", Dock "New Chat"), and only creates a new
    /// window when there is none. Matches the sidebar New Chat button.
    @MainActor func showChatOverlay() {
        closePopoverAndPerform { [weak self] in
            if !ChatWindowManager.shared.startNewChatInLastFocusedWindow() {
                log.debug("No chat window; creating one via ChatWindowManager")
                ChatWindowManager.shared.createWindow()
            }
            self?.chatOverlayDidShow()
        }
    }

    /// Side effects of a chat window coming forward.
    @MainActor private func chatOverlayDidShow() {
        // start clipboard monitoring and do an immediate check
        ClipboardService.shared.startMonitoring()
        ClipboardService.shared.checkPasteboard()

        // Pause VAD when chat window is shown (like when VAD detects a agent)
        // This allows voice input to work without competing for the microphone
        Task {
            await VADService.shared.pause()
        }

        log.debug("Chat window shown, count=\(ChatWindowManager.shared.windowCount)")
        NotificationCenter.default.post(name: .chatOverlayActivated, object: nil)
    }

    /// Onboarding is done: the first chat takes over from the onboarding
    /// window, morphing out of it when no chat window exists yet.
    @MainActor fileprivate func handOffToChat(from window: NSWindow) {
        // Invalidate model cache so models downloaded during onboarding are visible.
        ModelPickerItemCache.shared.invalidateCache()
        let opened: @MainActor () -> Void = { [weak self] in
            self?.chatOverlayDidShow()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                // Fresh installs deferred any live announcement behind
                // onboarding; recheck now that the chat window is up
                // to host it. Its guard defers again while the import
                // prompt is on screen.
                self?.presentAnnouncementIfEligible()
            }
        }
        if ChatWindowManager.shared.windowCount == 0 {
            OnboardingHandoff.run(from: window, opened: opened)
        } else {
            window.close()
            ChatWindowManager.shared.showHomeSurface()
            chatOverlayDidShow()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.presentAnnouncementIfEligible()
            }
        }
    }

    /// Start a new chat for a specific agent (used by VAD): a tab in the
    /// existing chat window when one exists, otherwise a new window.
    @MainActor func showChatOverlay(forAgentId agentId: UUID) {
        closePopoverAndPerform {
            if !ChatWindowManager.shared.startNewChatInLastFocusedWindow(agentId: agentId) {
                log.debug(
                    "No chat window; creating one for agent \(agentId, privacy: .public) via ChatWindowManager"
                )
                ChatWindowManager.shared.createWindow(agentId: agentId)
            }

            log.debug("Chat window shown for agent, count=\(ChatWindowManager.shared.windowCount)")
            NotificationCenter.default.post(name: .chatOverlayActivated, object: nil)
        }
    }

    /// Close the last focused chat overlay (legacy API for backward compatibility)
    @MainActor func closeChatOverlay() {
        if let lastId = ChatWindowManager.shared.lastFocusedWindowId {
            ChatWindowManager.shared.closeWindow(id: lastId)
        }
        log.debug("Chat overlay closed via closeChatOverlay")
    }
}

extension Notification.Name {
    static let chatOverlayActivated = Notification.Name("chatOverlayActivated")
    static let toolsListChanged = Notification.Name("toolsListChanged")
}

// MARK: - Acknowledgements Window
extension AppDelegate {
    private static var acknowledgementsWindow: NSWindow?

    @MainActor public func showAcknowledgements() {
        closePopoverAndPerform {
            // Reuse existing window if already open
            if let existingWindow = Self.acknowledgementsWindow, existingWindow.isVisible {
                existingWindow.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return
            }

            let themeManager = ThemeManager.shared
            let contentView = AcknowledgementsView()
                .environment(\.theme, themeManager.currentTheme)

            let hostingController = NSHostingController(rootView: contentView)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Acknowledgements"
            window.contentViewController = hostingController
            window.center()
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            Self.acknowledgementsWindow = window

            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// MARK: - Updates
extension AppDelegate {
    /// Osaurus ▸ Check for Updates…
    @MainActor public func checkForUpdates() {
        updater.checkForUpdates()
    }
}

// MARK: - Keyboard Shortcuts Window
extension AppDelegate {
    private static var keyboardShortcutsWindow: NSWindow?

    /// Help ▸ Keyboard Shortcuts and /help.
    @MainActor public func showKeyboardShortcuts() {
        closePopoverAndPerform {
            if let existingWindow = Self.keyboardShortcutsWindow, existingWindow.isVisible {
                existingWindow.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return
            }

            let contentView = KeyboardShortcutsView()
                .environment(\.theme, ThemeManager.shared.currentTheme)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 640),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = AppShortcut.keyboardShortcuts.title
            window.contentViewController = NSHostingController(rootView: contentView)
            // The hosting controller shrinks the window to the view's minimum.
            window.setContentSize(NSSize(width: 600, height: 640))
            window.center()
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            Self.keyboardShortcutsWindow = window

            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// MARK: - Onboarding Window
extension AppDelegate {
    private static var onboardingWindow: NSWindow?

    @MainActor public func showOnboardingWindow(forceFresh: Bool = false) {
        closePopoverAndPerform { [weak self] in
            guard let self = self else { return }
            // Reuse existing window if already open (unless forcing a fresh flow)
            if !forceFresh, let existingWindow = Self.onboardingWindow, existingWindow.isVisible {
                existingWindow.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return
            }

            // Close existing window when forcing a fresh flow
            if forceFresh {
                Self.onboardingWindow?.close()
                Self.onboardingWindow = nil
            }

            let contentView = OnboardingView(
                onComplete: { [weak self] in
                    guard let window = Self.onboardingWindow else { return }
                    Self.onboardingWindow = nil
                    self?.handOffToChat(from: window)
                }
            )

            // Use NSHostingView directly in an NSView container to avoid
            // auto-sizing issues. The onboarding window opens at 1000×640;
            // only the handoff resizes it, morphing it into the chat frame.
            let windowWidth: CGFloat = OnboardingMetrics.windowWidth
            let windowHeight: CGFloat = OnboardingMetrics.windowHeight

            // The onboarding chrome follows the app theme, light or dark.
            let theme = ThemeManager.shared.currentTheme
            let hostingView = NSHostingView(
                rootView: contentView.environment(\.theme, theme)
            )
            hostingView.translatesAutoresizingMaskIntoConstraints = false
            // Disable SwiftUI-driven auto-sizing of the hosting view; the
            // window size is fixed. Without this, NSHostingView (macOS 14+)
            // reports the SwiftUI content's intrinsic size and can grow the
            // hosting view past the container, producing a tall narrow window.
            if #available(macOS 13.0, *) {
                hostingView.sizingOptions = []
            }

            let containerView = NSView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight))
            containerView.addSubview(hostingView)

            NSLayoutConstraint.activate([
                hostingView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
                hostingView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
                hostingView.topAnchor.constraint(equalTo: containerView.topAnchor),
                hostingView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
            ])

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = ""
            window.contentView = containerView
            window.center()
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            window.backgroundColor = NSColor(OnboardingPalette.windowBackground)
            // The landscape's dino can be picked up and dragged, so the
            // window moves by its titlebar strip only.
            window.isMovableByWindowBackground = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.animationBehavior = .none

            Self.onboardingWindow = window

            // The window arrives gently; the scene inside resolves on its own.
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            window.alphaValue = 0
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = reduceMotion ? 0.2 : OnboardingChoreography.time(0.6)
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                window.animator().alphaValue = 1
            }
        }
    }

}

// MARK: Settings
extension AppDelegate {
    /// Opens Settings in the chat window the person is in (a new one when
    /// none is up), on `initialTab` when given. Settings is a destination
    /// of the chat window, like Workflows; the name predates that.
    @MainActor public func showManagementWindow(
        initialTab: ManagementTab? = nil,
        deeplinkAgentId: UUID? = nil,
        deeplinkRemoteAgentId: UUID? = nil
    ) {
        if initialTab == .workflows {
            ChatWindowManager.shared.showWorkflowsSurface()
            return
        }
        if initialTab == .insights {
            ChatWindowManager.shared.showInsightsSurface()
            return
        }
        if initialTab == .home {
            ChatWindowManager.shared.showHomeSurface()
            return
        }
        let state = ManagementStateManager.shared
        if let deeplinkAgentId, AgentManager.shared.agent(for: deeplinkAgentId)?.isBuiltIn == false {
            state.pendingAgentDetailId = deeplinkAgentId
        }
        if let deeplinkRemoteAgentId {
            state.pendingRemoteAgentDetailId = deeplinkRemoteAgentId
        }
        closePopoverAndPerform {
            // The Models grid would otherwise not notice external models
            // the user deleted on disk while the app stayed running. Prune
            // them off the main thread; the same refresh also invalidates
            // cached availability when an external source disappears or
            // returns.
            Task.detached(priority: .utility) {
                ExternalModelLocator.pruneMissing()
            }
            ChatWindowManager.shared.showSettingsSurface(tab: initialTab)
        }
    }

    /// Opens Settings on the Agents tab and deep-links into a
    /// specific agent's detail view, optionally focusing an inner tab and/or a
    /// saved view. The `.agentDetailDeeplink` post is deferred a beat because
    /// `AgentsView` / `AgentDetailView` only attach their `.onReceive` once the
    /// management hierarchy mounts — on a cold-launch open the observers aren't
    /// listening yet when this is called.
    ///
    /// - Parameters:
    ///   - agentId: The target agent.
    ///   - tab: A `DetailTab.rawValue` (e.g. `"subagents"`, `"views"`) to
    ///     focus, or `nil` to leave the detail view on its default tab.
    ///   - viewRef: An optional saved-view name to highlight within the tab.
    @MainActor public func showAgentDetail(
        agentId: UUID,
        tab: String? = nil,
        viewRef: String? = nil
    ) {
        // The built-in Default agent has no configuration detail — land on the
        // all-agents list instead of posting a deep-link the Agents view would
        // just swallow (`detailAgent` drops built-ins).
        guard agentId != Agent.defaultId else {
            showManagementWindow(initialTab: .agents)
            return
        }
        showManagementWindow(initialTab: .agents)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            var payload: [String: Any] = ["agentId": agentId]
            if let tab { payload["tab"] = tab }
            if let viewRef, !viewRef.isEmpty { payload["viewRef"] = viewRef }
            NotificationCenter.default.post(
                name: .agentDetailDeeplink,
                object: nil,
                userInfo: payload
            )
        }
    }
}

// MARK: - Router Announcements Dialog
extension AppDelegate {
    /// Present the first unseen router-served announcement (launches,
    /// events, heads-ups — see `AnnouncementsService`) when its own
    /// gates allow it AND nothing critical is in progress. A blocked attempt
    /// does NOT consume eligibility — the next launch/foreground activation
    /// or onboarding completion simply rechecks while the announcement is
    /// still live on the router.
    ///
    /// Presents from the service's cache only; the launch and activation
    /// call sites refresh the feed first (`refreshIfDue`), the chained
    /// first-run dialogs just recheck.
    ///
    /// Returns `nil` when a dialog was presented, otherwise a short,
    /// developer-facing token naming the gate that deferred it. Production
    /// callers ignore it; the DEBUG dock item surfaces it so a silent
    /// deferral is diagnosable instead of looking like a no-op.
    @MainActor
    @discardableResult
    func presentAnnouncementIfEligible() -> String? {
        // Headless keychain-free live-proof launches never show UI; the
        // keychain-free UI-proof mode (`OSAURUS_KEYCHAIN_FREE_SHOW_UI=1`)
        // does, and is how this dialog is exercised without a signed build.
        guard !keychainDisabledTestMode || keychainDisabledUIPresentationMode else {
            return "keychain-free headless mode"
        }

        let service = AnnouncementsService.shared
        guard let announcement = service.eligibleAnnouncement else {
            return service.isPresenting ? "already presenting" : "no eligible announcement (none live or all seen)"
        }

        // Defer instead of stacking: onboarding flow (fresh installs see the
        // dialog after it completes, via the onboarding-completion recheck),
        // the pending telemetry-consent prompt, any AppKit modal or attached
        // sheet, any themed alert anywhere, a blocking in-chat or Computer
        // Use prompt awaiting the user, a streaming chat turn, or an active
        // background agent task (the current Work Mode equivalent).
        guard !OnboardingService.shared.shouldShowOnboarding else { return "onboarding pending" }
        guard !TelemetryService.shared.needsConsentDecision else { return "telemetry consent pending" }
        guard NSApp.modalWindow == nil else { return "AppKit modal window up" }
        guard !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else { return "attached sheet up" }
        guard !ThemedAlertCenter.shared.hasAnyActiveAlert else { return "another themed alert is active" }
        guard ComputerUsePromptQueue.shared.pending.isEmpty,
            ComputerUsePromptQueue.shared.pendingConsent.isEmpty
        else { return "Computer Use prompt pending" }
        guard !ChatWindowManager.shared.isAnySessionStreaming else { return "a chat session is streaming" }
        guard !ChatWindowManager.shared.hasAnyBlockingPromptOverlay else { return "blocking in-chat prompt up" }
        guard !BackgroundTaskManager.shared.backgroundTasks.values.contains(where: { $0.status.isActive })
        else { return "background agent task active" }

        // Host in the user's landing window (same routing as the telemetry
        // consent prompt) so the dialog behaves like an app modal and recedes
        // when Osaurus deactivates. A chat window that exists but is hidden
        // (the hotkey toggle orders it out) must not host it — the alert
        // would sit invisibly until the user happened to reopen that window
        // — so fall through to the screen-level toast overlay instead.
        let scope: ThemedAlertScope
        if let chatId = ChatWindowManager.shared.lastFocusedWindowId,
            ChatWindowManager.shared.getNSWindow(id: chatId)?.isVisible == true {
            scope = .chat(chatId)
        } else {
            scope = .toastOverlay
        }

        // Seen is persisted at presentation time, so even a force-quit while
        // the dialog is up can't make it reappear.
        service.willPresent(announcement)
        let slug = announcement.slug
        FeatureTelemetry.announcementShown(slug: slug)

        // The dismiss button carries the cancel role so Escape and an outside
        // click follow the same permanent-dismiss path. With CTAs it is
        // promoted to the corner X; alone it renders inline as the primary
        // "Got it" and also takes Return.
        let ctas = announcement.actionableCTAs
        let dismissButton = AlertButtonConfig.cancel(ctas.isEmpty ? L("Got it") : L("Close")) {
            service.markSeen(slug)
            FeatureTelemetry.announcementClicked(slug: slug, action: "dismiss")
        }

        // Primary-styled CTA first: the dialog accent-styles (and binds
        // Return to) the first role-nil button.
        let ordered = ctas.enumerated().sorted { lhs, rhs in
            if lhs.element.isPrimary != rhs.element.isPrimary { return lhs.element.isPrimary }
            return lhs.offset < rhs.offset
        }
        var buttons: [AlertButtonConfig] = [dismissButton]
        var seenLabels: Set<String> = [dismissButton.title]
        for (index, cta) in ordered where cta.resolvedURL != nil {
            // Button rows are keyed by title; a duplicate label would
            // collapse two CTAs into one.
            var label = cta.label
            while !seenLabels.insert(label).inserted { label += " " }
            buttons.append(
                .primary(label) { [weak self] in
                    service.markSeen(slug)
                    FeatureTelemetry.announcementClicked(
                        slug: slug, action: "cta", ctaKind: cta.kind, ctaIndex: index)
                    self?.openAnnouncementCTA(cta)
                })
        }

        let requestId = UUID()
        ThemedAlertCenter.shared.present(
            ThemedAlertRequest(
                id: requestId,
                title: announcement.title,
                message: nil,
                accessory: AnyView(
                    AnnouncementDialogContent(
                        body: announcement.body,
                        imageURL: announcement.resolvedImageURL
                    )
                ),
                buttons: buttons,
                showsCloseButton: !ctas.isEmpty,
                width: 400,
                onDismiss: {
                    service.didDismiss()
                    ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId)
                }
            ),
            scope: scope
        )
        return nil
    }

    /// An announcement button, from the dialog or from Help.
    func openAnnouncementCTA(_ cta: OsaurusRouterAnnouncement.CTA) {
        guard let url = cta.resolvedURL else { return }
        if cta.isDeepLink {
            handleOsaurusDeepLink(url)
        } else {
            // `open` makes a synchronous XPC round-trip to LaunchServices
            // that can block for seconds while the browser cold-launches and
            // hang the main thread; NSWorkspace is thread-safe, so fire it
            // off main.
            DispatchQueue.global(qos: .userInitiated).async {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

// MARK: - Import History Prompt
extension AppDelegate {
    /// Present the one-time post-onboarding "import your chat history"
    /// suggestion for brand-new users. The caller has already verified
    /// the completing user is a fresh install; this checks the persisted
    /// once-per-user gate and defers behind any competing modal. A
    /// blocked attempt does not consume eligibility, but in practice the
    /// only trigger is onboarding completion, so a deferred prompt is
    /// simply never shown — the sidebar's Import button remains the
    /// discoverable entry point.
    @MainActor
    func presentImportHistoryPromptIfEligible() {
        guard !keychainDisabledTestMode else { return }

        let gate = ImportHistoryPromptGate.shared
        guard gate.isEligible else { return }

        guard NSApp.modalWindow == nil else { return }
        guard !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else { return }
        guard !ThemedAlertCenter.shared.hasAnyActiveAlert else { return }

        // Host in the user's landing window (same routing as the Product
        // Hunt dialog): the chat window that just opened after onboarding,
        // else the screen-level toast overlay.
        let scope: ThemedAlertScope
        if let chatId = ChatWindowManager.shared.lastFocusedWindowId,
            ChatWindowManager.shared.windowExists(id: chatId) {
            scope = .chat(chatId)
        } else {
            scope = .toastOverlay
        }

        // Seen is persisted at presentation time, so even a force-quit
        // while the dialog is up can't make it reappear.
        gate.willPresent()
        FeatureTelemetry.importHistoryPromptShown()

        let requestId = UUID()
        let sheet = ImportGuideSheet(showsSkipToggle: false) {
            FeatureTelemetry.importHistoryPromptClicked(action: "import")
            ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId)
            // nil agent = default agent. `onOpen` stays nil: post-onboarding
            // there is no sidebar selection to route through; imported
            // sessions still refresh every window via `.chatSessionsImported`.
            ChatSessionImportCoordinator.run(
                agentId: nil, scope: scope, source: .onboardingPrompt, onOpen: nil)
        }
        ThemedAlertCenter.shared.present(
            ThemedAlertRequest(
                id: requestId,
                title: L("Import your chat history"),
                message: nil,
                // Skip carries the cancel role so the corner X, Escape, and
                // an outside click all follow the same permanent-dismiss
                // path — and all count as "skip". Choose File dismisses the
                // alert directly, so the two actions can't double-fire.
                buttons: [
                    .cancel(L("Skip")) {
                        FeatureTelemetry.importHistoryPromptClicked(action: "skip")
                    }
                ],
                showsCloseButton: true,
                customContent: AnyView(sheet),
                width: 470,
                onDismiss: { [weak self] in
                    gate.didDismiss()
                    ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId)
                    // Run the next first-run dialog (if any) straight after
                    // this one.
                    self?.presentAnnouncementIfEligible()
                }
            ),
            scope: scope
        )
    }
}
