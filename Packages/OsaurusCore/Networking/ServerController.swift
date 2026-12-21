//
//  ServerController.swift
//  osaurus
//
//  Created by Terence on 8/17/25.
//

import Combine
import Darwin
import Foundation
@preconcurrency import MLXLMCommon
import NIOCore
import NIOHTTP1
import NIOPosix

/// Main controller responsible for managing the server lifecycle
@MainActor
final class ServerController: ObservableObject {
    // MARK: - Published Properties

    @Published var isRunning: Bool = false
    @Published var lastErrorMessage: String?
    @Published var serverHealth: ServerHealth = .stopped
    @Published var localNetworkAddress: String = "127.0.0.1"
    /// Set while Only Listen on This Adapter is on but the chosen adapter is
    /// down, so the server is reachable from this Mac only.
    @Published var networkAdapterWarning: String?
    @Published var configuration: ServerConfiguration = .default
    /// Canonical vmlx runtime settings (network/cache/concurrency/etc.).
    /// The Server → Settings tab edits this; `configuration` is
    /// projected from it on every save so the NIO socket layer keeps
    /// working unchanged.
    @Published var runtimeSettings: VMLXServerRuntimeSettings = .init()
    @Published var activeRequestCount: Int = 0
    @Published var isRestarting: Bool = false

    // Provide shared access to configuration for non-UI callers
    nonisolated static func sharedConfiguration() async -> ServerConfiguration? {
        await MainActor.run { [weak shared = ServerControllerHolder.shared.controller] in
            shared?.configuration
        }
    }

    /// Agent-detail views are not constructed with the Server environment
    /// object. Route their explicit Spawn fan-out edits through the live
    /// controller so persistence, RuntimeConfig invalidation, and every open
    /// Server / Spawn settings surface observe one atomic value.
    static func applyAgentSpawnBatchLimit(_ requested: Int) async {
        let normalized = SpawnBatchConcurrencyContract.normalized(requested)
        guard let controller = ServerControllerHolder.shared.controller else {
            var settings = ServerRuntimeSettingsStore.snapshot()
            settings.concurrency.maxConcurrentSequences = normalized
            ServerRuntimeSettingsStore.save(settings)
            SubagentConfigurationStore.mutate { configuration in
                configuration.budgets.maxParallelSpawns = normalized
            }
            return
        }
        await controller.applySpawnBatchLimit(normalized)
    }

    /// Applies runtime settings on behalf of the declarative
    /// `osaurus_config` surface (its `server:` section). Routes through the live controller when one is
    /// wired (restart-aware: port/expose/CORS changes restart the NIO
    /// socket, cache/multimodal changes unload models). Returns `nil`
    /// when no controller exists yet — the settings are persisted and
    /// take effect when the server starts.
    static func applyRuntimeSettingsFromConfigureTool(
        _ settings: VMLXServerRuntimeSettings,
        mtpSelectionIsFamilyDefault: Bool = false
    ) async -> RuntimeSettingsApplyEffects? {
        guard let controller = ServerControllerHolder.shared.controller else {
            if mtpSelectionIsFamilyDefault {
                ServerRuntimeSettingsStore.saveFamilyMTPDefault(settings)
            } else {
                ServerRuntimeSettingsStore.save(settings)
            }
            return nil
        }
        return await controller.saveRuntimeSettings(settings, mtpSelectionIsFamilyDefault: mtpSelectionIsFamilyDefault)
    }

    /// Current runtime settings + server liveness for the declarative
    /// configure surface (exporter/applier). Prefers the live controller's
    /// published value (identical to the store snapshot after every
    /// save, but authoritative mid-flight).
    static func runtimeSettingsForConfigureTool() -> (
        settings: VMLXServerRuntimeSettings, isRunning: Bool
    ) {
        if let controller = ServerControllerHolder.shared.controller {
            return (controller.runtimeSettings, controller.isRunning)
        }
        return (ServerRuntimeSettingsStore.snapshot(), false)
    }

    /// Current app-shell configuration for the declarative configure
    /// surface (exporter). Prefers the live controller's
    /// published value.
    static func appShellSettingsForConfigureTool() -> ServerConfiguration {
        ServerControllerHolder.shared.controller?.configuration
            ?? ServerConfigurationStore.load()
            ?? .default
    }

    /// Applies app-shell settings (start at login / hide dock icon) on
    /// behalf of the declarative `osaurus_config` surface, mirroring the
    /// General settings pane: persist, sync the live controller's
    /// published configuration, and (re)register the login item.
    static func applyAppShellSettingsFromConfigureTool(
        startAtLogin: Bool?,
        hideDockIcon: Bool?
    ) {
        let controller = ServerControllerHolder.shared.controller
        var configuration =
            controller?.configuration
            ?? ServerConfigurationStore.load()
            ?? .default
        let previousStartAtLogin = configuration.startAtLogin
        if let startAtLogin { configuration.startAtLogin = startAtLogin }
        if let hideDockIcon { configuration.hideDockIcon = hideDockIcon }
        ServerConfigurationStore.save(configuration)
        controller?.configuration = configuration
        if let startAtLogin, startAtLogin != previousStartAtLogin {
            LoginItemService.shared.applyStartAtLogin(startAtLogin)
        }
    }

    /// Convenience property for accessing port
    var port: Int {
        get { configuration.port }
        set { configuration.port = newValue }
    }

    // MARK: - Private Properties

    private var serverActor: OsaurusServer?
    private var runtimeSettingsCancellable: AnyCancellable?
    /// Addresses the running server listens on; empty while stopped.
    private var listeningHosts: [String] = []
    private var networkChangeWatcher: NetworkChangeWatcher?
    private var networkChangeTask: Task<Void, Never>?

    // Singleton holder to allow async access to the current controller instance when injected as EnvironmentObject
    @MainActor
    private struct ServerControllerHolder {
        static var shared = ServerControllerHolder()
        weak var controller: ServerController?
        private init() {}
    }

    // MARK: - Generation Activity Signals (nonisolated for low overhead cross-actor calls)
    nonisolated static func signalGenerationStart() {
        Task { @MainActor in
            if let controller = ServerControllerHolder.shared.controller {
                controller.activeRequestCount &+= 1
            }
        }
    }

    nonisolated static func signalGenerationEnd() {
        Task { @MainActor in
            if let controller = ServerControllerHolder.shared.controller {
                controller.activeRequestCount = max(0, controller.activeRequestCount - 1)
            }
        }
    }

    // MARK: - Public Methods

    /// Brings the embedded HTTP server up on the live controller instance if it
    /// is not already running. Used by the App Intents surface to provide a
    /// fast, headless server-up path before issuing a localhost request. No-op
    /// when no controller has been wired (e.g. the app has not finished
    /// launching), in which case callers fall back to retry-with-backoff.
    static func ensureRunning() async {
        guard let controller = ServerControllerHolder.shared.controller else { return }
        await controller.startWhenAsked()
    }

    /// Why the server isn't taking requests, or nil while it is (or before
    /// a controller is wired, when there is nothing to tell yet).
    static func notRunningReason() -> String? {
        guard let controller = ServerControllerHolder.shared.controller, !controller.isRunning else { return nil }
        if let error = controller.lastErrorMessage { return error }
        return controller.configuration.startServerWhenAsked
            ? L("The server isn't running.")
            : Self.serverOffMessage
    }

    /// True when the server is stopped and Start When Asked is off, so a
    /// request should say so instead of waiting for it.
    static func isOffByChoice() -> Bool {
        guard let controller = ServerControllerHolder.shared.controller else { return false }
        return !controller.isRunning && !controller.configuration.startServerWhenAsked
    }

    static var serverOffMessage: String {
        L("The Osaurus server is off. Turn it on from Server in Osaurus, or allow Start When Asked.")
    }

    /// Whether the server starts as Osaurus opens. A launch by the
    /// `osaurus` command is a request, so Start When Asked covers it too.
    nonisolated static func startsOnLaunch(_ configuration: ServerConfiguration, launchedByCLI: Bool) -> Bool {
        configuration.startServerOnLaunch || (launchedByCLI && configuration.startServerWhenAsked)
    }

    /// Starts a stopped server for a Shortcut or the `osaurus` command,
    /// unless the user turned off Start When Asked.
    func startWhenAsked() async {
        guard !isRunning, configuration.startServerWhenAsked else { return }
        await startServer()
    }

    /// Saves When Osaurus Opens and Start When Asked. Neither changes
    /// whether the server is running now.
    func setStartPolicy(onLaunch: Bool, whenAsked: Bool) {
        guard configuration.startServerOnLaunch != onLaunch || configuration.startServerWhenAsked != whenAsked
        else { return }
        configuration.startServerOnLaunch = onLaunch
        configuration.startServerWhenAsked = whenAsked
        saveConfiguration()
    }

    /// Starts the server with current configuration
    func startServer() async {
        guard !isRunning else { return }
        guard configuration.isValidPort else {
            lastErrorMessage = "Invalid port: \(configuration.port). Port must be between 1 and 65535."
            serverHealth = .error(lastErrorMessage!)
            return
        }

        serverHealth = .starting

        do {
            var plan = Self.listeningPlan(for: configuration, adapters: NetworkInterfaces.list())
            let bindHost = plan.hosts.joined(separator: ",")
            self.localNetworkAddress = plan.displayAddress
            self.networkAdapterWarning = plan.unavailableAdapter.map(Self.unavailableAdapterMessage)

            print("[Osaurus] Starting NIO server on \(bindHost):\(configuration.port)")
            MobileConnectLog.write(
                "server: starting on \(bindHost):\(configuration.port) exposeToNetwork=\(configuration.exposeToNetwork) adapter=\(configuration.networkInterface ?? "automatic") listenOnlyOnAdapter=\(configuration.bindToNetworkInterface) lan=\(localNetworkAddress)"
            )

            // Ensure any previous instance is shut down
            try await stopServerIfNeeded()

            // A port still held, most often by an Osaurus that is quitting
            // as this one launches, is retried for a few seconds before
            // giving up: otherwise the survivor runs with no server at all.
            var attempt = 1
            var server = OsaurusServer()
            while true {
                do {
                    try await server.start(
                        Self.serverConfig(for: plan, configuration: configuration),
                        serverConfiguration: self.configuration
                    )
                    break
                } catch where Self.isAddressInUse(error) && attempt < Self.bindAttempts {
                    MobileConnectLog.write(
                        "server: port \(configuration.port) busy, retrying (\(attempt)/\(Self.bindAttempts))"
                    )
                    attempt += 1
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    server = OsaurusServer()
                } catch {
                    // The adapter lost its address between reading it and
                    // binding it: serve this Mac rather than nobody.
                    guard let fallback = Self.fallbackPlan(after: error, from: plan, configuration: configuration)
                    else { throw error }
                    MobileConnectLog.write(
                        "server: \(plan.hosts.joined(separator: ",")) not available (\(error)), serving this Mac only"
                    )
                    plan = fallback
                    localNetworkAddress = plan.displayAddress
                    networkAdapterWarning = plan.unavailableAdapter.map(Self.unavailableAdapterMessage)
                    server = OsaurusServer()
                }
            }
            self.serverActor = server
            self.listeningHosts = plan.hosts

            // Update state
            isRunning = true
            updateNetworkPathMonitor()
            serverHealth = .running
            lastErrorMessage = nil
            FeatureTelemetry.serverStarted()
            MobileConnectLog.write("server: listening on \(plan.hosts.joined(separator: ",")):\(configuration.port)")
            print("[Osaurus] NIO server started successfully on port \(configuration.port)")
            // One-line record of the effective inference policy so any
            // benchmark or bug report can state exactly which knobs were in
            // force without scraping Settings. Values here are the resolved
            // ones (after Settings/UserDefaults precedence), not the raw keys.
            let idleResidency: String
            switch configuration.modelIdleResidencyPolicy {
            case .automatic:
                let limit = configuration.modelAutomaticIdleLimitSeconds.map(String.init) ?? "off"
                idleResidency = "automatic(idle_limit=\(limit))"
            case .immediately: idleResidency = "immediately"
            case .afterSeconds(let seconds): idleResidency = "after_seconds(\(seconds))"
            case .never: idleResidency = "never"
            }
            print(
                "[Osaurus] inference policy: maxBatchSize=\(InferenceFeatureFlags.mlxBatchEngineMaxBatchSize) "
                    + "eviction=\(configuration.modelEvictionPolicy.rawValue) "
                    + "idleResidency=\(idleResidency)"
            )

            RelayTunnelManager.shared.reconnectIfNeeded(port: configuration.port)
        } catch {
            handleServerError(error)
        }
    }

    /// Restarts the server to apply configuration changes
    func restartServer() async {
        isRestarting = true
        serverHealth = .restarting
        defer { isRestarting = false }
        if serverActor != nil || isRunning {
            await stopServer()
        }
        await startServer()
    }

    /// Stops the running server
    func stopServer() async {
        // If nothing to stop, return
        guard serverActor != nil else { return }
        if !isRestarting { serverHealth = .stopping }
        print("[Osaurus] Stopping NIO server...")

        RelayTunnelManager.shared.disconnectAll()
        isRunning = false

        // Stop the actor-backed server if present. The event-loop group is
        // process-shared (`SharedEventLoopGroups.server`), so stop only
        // closes channels — no thread/descriptor churn on restart.
        if let server = serverActor {
            await server.stop(gracefully: true)
            serverActor = nil
        }

        localNetworkAddress = "127.0.0.1"
        listeningHosts = []
        networkAdapterWarning = nil
        if !isRestarting { updateNetworkPathMonitor() }

        if !isRestarting { serverHealth = .stopped }
        print("[Osaurus] Server stopped successfully")
    }

    /// Ensures the server is properly shut down before app termination
    func ensureShutdown() async {
        HarnessGrantStore.shared.revokeAll()
        guard serverActor != nil else { return }

        print("[Osaurus] Ensuring NIO server shutdown before app termination")
        RelayTunnelManager.shared.disconnectAll()
        isRunning = false
        serverHealth = .stopping

        if let server = serverActor {
            // Termination path: bounded (`gracefully: false`) drain so a
            // lingering SSE child channel can't stall quit. The shared
            // event-loop group is never shut down, so there is no
            // mid-shutdown group to keep rooted (issue #860 no longer
            // applies).
            _ = await server.stop(gracefully: false)
            serverActor = nil
        }

        localNetworkAddress = "127.0.0.1"
        listeningHosts = []
        networkAdapterWarning = nil
        updateNetworkPathMonitor()

        print("[Osaurus] Server shutdown completed")
    }

    // Capture singleton pointer on init attach to UI
    init() {
        ServerControllerHolder.shared.controller = self
        if let saved = ServerConfigurationStore.load() {
            self.configuration = saved
        }
        // Read-only load. The legacy → vmlx migration (which writes to
        // `~/.osaurus/config/`) is intentionally deferred to
        // `bootstrapRuntimeSettings()` so a fresh install stays pristine
        // until the AppDelegate explicitly runs it during launch.
        let existingRuntimeSettings = ServerRuntimeSettingsStore.load()
        if let existing = existingRuntimeSettings {
            self.runtimeSettings = existing
        }
        // `server-runtime.json` is also writable through the admin HTTP
        // endpoint. Observe every successful store save so the published
        // controller value and any open Settings form follow the exact
        // snapshot consumed by runtime code.
        runtimeSettingsCancellable = NotificationCenter.default.publisher(
            for: ServerRuntimeSettingsStore.didSaveNotification
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Read only after reaching the owning actor. Capturing a
                // snapshot before this hop can replay an older notification
                // over a newer explicit Server or Spawn editor save.
                let latest = ServerRuntimeSettingsStore.snapshot()
                if self.runtimeSettings != latest {
                    self.runtimeSettings = latest
                }
                self.synchronizeSpawnBatchLimit(from: latest)
                await ModelRuntime.shared.refreshDiskCacheCaps()
            }
        }
        if let existingRuntimeSettings {
            synchronizeSpawnBatchLimit(from: existingRuntimeSettings)
        }
    }

    /// Runs the one-shot legacy → vmlx runtime-settings migration and
    /// publishes the result. Idempotent — on a non-fresh install
    /// `loadOrMigrate()` just returns the on-disk value without
    /// writing.
    ///
    /// Invoked from the AppDelegate during
    /// `applicationDidFinishLaunching`. `init()` skips this because
    /// `ServerController` is constructed as a stored property of the
    /// AppDelegate (i.e. before launch), and the migration's
    /// first-run `save()` would otherwise create
    /// `config/server-runtime.json` in `~/.osaurus/` before the app
    /// is fully up.
    func bootstrapRuntimeSettings() {
        self.runtimeSettings = ServerRuntimeSettingsStore.loadOrMigrate()
        synchronizeSpawnBatchLimit(from: runtimeSettings)
    }

    /// Applies an explicit edit from General -> Main Chat Spawn to the shared
    /// Server concurrency setting. Keeping this an origin-aware call avoids
    /// treating asynchronous persistence notifications as fresh user edits,
    /// which could otherwise replay an older value over a newer Server save.
    func applyMainChatBatchLimit(
        from configuration: SubagentConfiguration
    ) async {
        await applySpawnBatchLimit(
            SpawnBatchConcurrencyContract.configuredLimit(for: configuration)
        )
    }

    /// Origin-aware shared edit used by both the built-in and custom-agent
    /// Spawn editors. Runtime RAM admission and active occupancy may still
    /// execute a smaller wave, but no second configured fan-out value remains.
    func applySpawnBatchLimit(_ value: Int) async {
        let requested = SpawnBatchConcurrencyContract.normalized(value)
        // An explicit Spawn-editor action owns the value even when Automatic
        // currently resolves to the same number. Compare the persisted raw
        // override, not the resolved effective capacity, so nil -> requested
        // materializes the user's edit while an existing identical explicit
        // value remains a true no-op.
        guard runtimeSettings.concurrency.maxConcurrentSequences != requested else {
            synchronizeSpawnBatchLimit(from: runtimeSettings)
            return
        }
        var updated = runtimeSettings
        updated.concurrency.maxConcurrentSequences = requested
        _ = await saveRuntimeSettings(updated)
    }

    private func synchronizeSpawnBatchLimit(
        from settings: VMLXServerRuntimeSettings
    ) {
        let current = SubagentConfigurationStore.snapshot()
        let updated = SpawnBatchConcurrencyContract.applyingServerLimit(
            settings,
            to: current
        )
        guard updated != current else { return }
        SubagentConfigurationStore.mutate { configuration in
            configuration.budgets.maxParallelSpawns =
                updated.budgets.maxParallelSpawns
        }
    }

    /// Checks if the server is responsive
    func checkServerHealth() async -> Bool {
        guard isRunning else { return false }

        do {
            let url = URL(string: "http://127.0.0.1:\(port)/health")!
            let (_, response) = try await URLSession.shared.data(from: url)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            print("[Osaurus] Health check failed: \(error)")
            return false
        }
    }

    /// Saves the current configuration to disk
    func saveConfiguration() {
        let previous = ServerConfigurationStore.load()
        ServerConfigurationStore.save(configuration)
        if previous?.modelIdleResidencyPolicy != configuration.modelIdleResidencyPolicy
            || previous?.modelAutomaticIdleLimitSeconds != configuration.modelAutomaticIdleLimitSeconds
        {
            Task { await ModelRuntime.shared.refreshIdleResidencyPolicy() }
        }
    }

    /// Persists the supplied vmlx runtime settings, projects the
    /// network/CORS/generation slice back into the legacy
    /// `ServerConfiguration` JSON, and decides whether the NIO socket
    /// needs to restart.
    ///
    /// Fields that require a NIO restart: port, host (expose toggle),
    /// CORS origins.
    /// Fields that only need a runtime-config invalidate: generation and
    /// concurrency defaults consumed by `RuntimeConfig.snapshot()` on the next
    /// request.
    struct RuntimeSettingsApplyEffects: Equatable, Sendable {
        let unloadedModelCount: Int
        let restartedServer: Bool
        let invalidatedRuntimeConfig: Bool
    }

    @discardableResult
    func saveRuntimeSettings(
        _ requestedSettings: VMLXServerRuntimeSettings,
        mtpSelectionIsFamilyDefault: Bool = false
    ) async -> RuntimeSettingsApplyEffects {
        var settings =
            ServerRuntimeSettingsStore.canonicalizedContextAndKVPolicy(
                requestedSettings
            )
        settings.mtp = NativeMTPSelectionDefault.adaptiveSelection(settings.mtp)
        let previousRuntimeSettings = runtimeSettings
        let previousConfig = configuration
        let projected = ServerRuntimeSettingsStore.projectIntoLegacy(
            settings,
            base: previousConfig
        )
        let loadedModelRefreshNeeded = Self.loadedModelRuntimeInputsRequireRefresh(
            previous: previousRuntimeSettings,
            next: settings
        )

        runtimeSettings = settings
        if mtpSelectionIsFamilyDefault {
            ServerRuntimeSettingsStore.saveFamilyMTPDefault(settings)
        } else {
            ServerRuntimeSettingsStore.save(settings)
        }
        synchronizeSpawnBatchLimit(from: settings)

        let configChanged = projected != previousConfig
        let restartNeeded =
            previousConfig.port != projected.port
            || previousConfig.exposeToNetwork != projected.exposeToNetwork
            || previousConfig.allowedOrigins != projected.allowedOrigins
        let runtimeConfigChanged =
            Self.runtimeConfigInputsRequireInvalidate(
                previous: previousRuntimeSettings,
                next: settings
            )
            || previousConfig.genTopP != projected.genTopP
        let restartWasRequested = restartNeeded && isRunning

        if configChanged {
            configuration = projected
            saveConfiguration()
        }

        // A change of ONLY the speculative load inputs (the Speculative Decoding row) is judged per resident
        // model: one whose loaded graph already serves the new selection stays resident (MiniMax-M3.1's DSpark
        // Off <-> On: no 95 GB reload). Any other load input still clears every resident model.
        let unloadedModelCount: Int
        if Self.onlySpeculativeLoadInputsChanged(previous: previousRuntimeSettings, next: settings) {
            unloadedModelCount = await ModelRuntime.shared.applySpeculativeLoadChange(settings: settings)
            await ModelRuntime.shared.refreshDiskCacheCaps()
        } else if loadedModelRefreshNeeded {
            unloadedModelCount = await ModelRuntime.shared.cachedModelSummaries().count
            await ModelRuntime.shared.clearAll()
        } else {
            unloadedModelCount = 0
            await ModelRuntime.shared.refreshDiskCacheCaps()
        }
        if restartWasRequested {
            await restartServer()
        }
        if runtimeConfigChanged {
            await ModelRuntime.shared.invalidateConfig()
        }
        return RuntimeSettingsApplyEffects(
            unloadedModelCount: unloadedModelCount,
            restartedServer: restartWasRequested,
            invalidatedRuntimeConfig: runtimeConfigChanged
        )
    }

    /// Settings that are captured by a loaded `ModelContainer` or the
    /// container-owned `BatchEngine` must force a model refresh. Plain network
    /// and sampling defaults are applied elsewhere on the next request.
    nonisolated static func loadedModelRuntimeInputsRequireRefresh(
        previous: VMLXServerRuntimeSettings,
        next: VMLXServerRuntimeSettings
    ) -> Bool {
        // Only the MTP fields that change what gets LOADED force a reload.
        // Comparing the whole `mtp` struct meant changing the draft-token
        // depth — a per-request value — evicted every resident model, so a
        // quick depth switch cost a full 27B reload on the next turn. Even
        // these MAY not change a given bundle's load: `saveRuntimeSettings`
        // judges a speculative-only change per resident model
        // (`ModelRuntime.applySpeculativeLoadChange`).
        mtpLoadInputsChanged(previous: previous.mtp, next: next.mtp)
            || nonSpeculativeLoadInputsRequireRefresh(previous: previous, next: next)
    }

    /// The change touches load inputs, but only speculative-decoding ones: `saveRuntimeSettings` then asks each
    /// resident model whether its own load changes (`ModelRuntime.applySpeculativeLoadChange`) instead of clearing
    /// every resident model.
    nonisolated static func onlySpeculativeLoadInputsChanged(
        previous: VMLXServerRuntimeSettings,
        next: VMLXServerRuntimeSettings
    ) -> Bool {
        mtpLoadInputsChanged(previous: previous.mtp, next: next.mtp)
            && !nonSpeculativeLoadInputsRequireRefresh(previous: previous, next: next)
    }

    /// Every load input except the speculative-decoding ones.
    nonisolated static func nonSpeculativeLoadInputsRequireRefresh(
        previous: VMLXServerRuntimeSettings,
        next: VMLXServerRuntimeSettings
    ) -> Bool {
        previous.cache.requiresModelReload(comparedTo: next.cache)
            || previous.multimodal != next.multimodal
            // These values are consumed while constructing the model graph.
            // Compare effective settings so nil versus an explicit default
            // does not unload a resident model unnecessarily.
            || previous.effectivePerformance.tiedHeadCodec
                != next.effectivePerformance.tiedHeadCodec
            || previous.effectivePerformance.deepseekV4ActivationQAT
                != next.effectivePerformance.deepseekV4ActivationQAT
            // Memory Safety resolves the live KV cap, prefix-memory budget,
            // allocator cap, and companion-cache entry limit at model load.
            // Persisting a new profile while retaining the old container makes
            // the settings panel lie until a manual reload.
            || previous.memorySafety != next.memorySafety
    }

    /// Whether an MTP settings change alters what the model LOAD must produce.
    ///
    /// The MTP head is either in the graph or it is not, and that is decided at
    /// load: `mode == .off` loads without it, and a DFlash 2 drafter is a
    /// different set of weights entirely. Those need a reload.
    ///
    /// The DEPTH does not. `draftTokenLimit` only clamps the recommended depth
    /// downward, and the depth is applied per request — so it is re-resolved
    /// from current settings on each generate instead of being frozen at load.
    /// Auto vs Force-On admission is re-evaluated against immutable bundle
    /// evidence on every request, without reloading already-present weights.
    nonisolated static func mtpLoadInputsChanged(
        previous: VMLXServerMTPSettings,
        next: VMLXServerMTPSettings
    ) -> Bool {
        (previous.mode == .off) != (next.mode == .off)
            // The family default loads without the MTP head for every family except Qwen3.8 Flash-Next
            // (`resolvedMTPLaunch`), so leaving or entering it can change what the load must contain. Without a
            // reload, choosing On (Adaptive) for such a bundle kept a head-less resident model and never speculated.
            || (previous.mode == .familyDefault) != (next.mode == .familyDefault)
            || previous.dflash2DrafterPath != next.dflash2DrafterPath
            || previous.dflash2BlockSize != next.dflash2BlockSize
            || previous.keepDraftCacheSeparate != next.keepDraftCacheSeparate
            || previous.acceptedTokensOnlyEnterBaseCache
                != next.acceptedTokensOnlyEnterBaseCache
    }

    /// Settings captured by `RuntimeConfig.snapshot()` but not by a loaded
    /// model container must be re-read on the next request after saving.
    nonisolated static func runtimeConfigInputsRequireInvalidate(
        previous: VMLXServerRuntimeSettings,
        next: VMLXServerRuntimeSettings
    ) -> Bool {
        previous.generation != next.generation
            || previous.concurrency != next.concurrency
            || previous.mtp != next.mtp
    }

    // MARK: - Private Helpers

    /// Handles server startup errors
    private func handleServerError(_ error: Error) {
        print("[Osaurus] Failed to start server: \(error)")
        MobileConnectLog.write("server: FAILED to start on port \(configuration.port): \(error)")
        isRunning = false
        listeningHosts = []
        updateNetworkPathMonitor()
        let desc = error.localizedDescription.lowercased()
        if Self.isAddressInUse(error) {
            lastErrorMessage =
                "Port \(configuration.port) is already in use. Choose a different port in Settings."
        } else if desc.contains("permission denied") || desc.contains("eacces") {
            lastErrorMessage = "Permission denied for port \(configuration.port). Use a port above 1024."
        } else {
            lastErrorMessage = error.localizedDescription
        }
        serverHealth = .error(lastErrorMessage ?? error.localizedDescription)
    }

    /// Binds tried, a second apart, while the port is in use.
    private static let bindAttempts = 6

    nonisolated static func isAddressInUse(_ error: Error) -> Bool {
        let desc = "\(error) \(error.localizedDescription)".lowercased()
        return desc.contains("address already in use") || desc.contains("eaddrinuse") || desc.contains("errno: 48")
    }

    /// `EADDRNOTAVAIL`: no adapter holds the address any more.
    nonisolated static func isAddressNotAvailable(_ error: Error) -> Bool {
        let desc = "\(error) \(error.localizedDescription)".lowercased()
        return desc.contains("can't assign requested address") || desc.contains("eaddrnotavail")
            || desc.contains("errno: 49")
    }

    private func stopServerIfNeeded() async throws {
        if serverActor != nil {
            await stopServer()
        }
    }

    // MARK: - Network adapter

    /// Where the server listens and which address it shows.
    struct ListeningPlan: Equatable, Sendable {
        let hosts: [String]
        let displayAddress: String
        /// The chosen adapter, when Only Listen on This Adapter is on but the
        /// adapter has no IPv4 address. The server then serves this Mac only.
        let unavailableAdapter: String?
    }

    nonisolated static func listeningPlan(
        for configuration: ServerConfiguration,
        adapters: [NetworkAdapter]
    ) -> ListeningPlan {
        guard configuration.exposeToNetwork else {
            return ListeningPlan(hosts: ["127.0.0.1"], displayAddress: "127.0.0.1", unavailableAdapter: nil)
        }
        guard configuration.restrictsToNetworkInterface, let name = configuration.networkInterface else {
            return ListeningPlan(
                hosts: ["0.0.0.0"],
                displayAddress: NetworkInterfaces.primaryIPv4(
                    preferred: configuration.networkInterface,
                    among: adapters
                ),
                unavailableAdapter: nil
            )
        }
        guard let ipv4 = adapters.first(where: { $0.name == name })?.ipv4 else {
            return ListeningPlan(hosts: ["127.0.0.1"], displayAddress: "127.0.0.1", unavailableAdapter: name)
        }
        return ListeningPlan(hosts: ["127.0.0.1", ipv4], displayAddress: ipv4, unavailableAdapter: nil)
    }

    /// What the NIO server is started with. Loopback callers are trusted
    /// only while nothing but this Mac can connect.
    nonisolated static func serverConfig(
        for plan: ListeningPlan,
        configuration: ServerConfiguration
    ) -> OsaurusServer.Config {
        var boundInterfaces: [String: String] = [:]
        if configuration.restrictsToNetworkInterface, let name = configuration.networkInterface {
            for host in plan.hosts where host != "127.0.0.1" {
                boundInterfaces[host] = name
            }
        }
        return OsaurusServer.Config(
            host: plan.hosts[0],
            additionalHosts: Array(plan.hosts.dropFirst()),
            boundInterfaces: boundInterfaces,
            port: configuration.port,
            trustLoopback: !configuration.exposeToNetwork
        )
    }

    /// The plan to retry with when binding the chosen adapter's address
    /// failed because the adapter no longer holds it. Never widens access.
    nonisolated static func fallbackPlan(
        after error: Error,
        from plan: ListeningPlan,
        configuration: ServerConfiguration
    ) -> ListeningPlan? {
        guard configuration.restrictsToNetworkInterface, plan.hosts.count > 1, isAddressNotAvailable(error)
        else { return nil }
        return listeningPlan(for: configuration, adapters: [])
    }

    nonisolated static func unavailableAdapterMessage(_ name: String) -> String {
        String(
            format: L("Network adapter %@ isn't connected, so Osaurus is serving this Mac only. It listens on the adapter again when it reconnects."),
            name
        )
    }

    /// Whether a change of adapter fields alone changes where a running
    /// server listens. A display-only change just refreshes the address.
    nonisolated static func networkAdapterChangeRequiresRestart(
        previous: ServerConfiguration,
        next: ServerConfiguration
    ) -> Bool {
        guard previous.restrictsToNetworkInterface || next.restrictsToNetworkInterface else { return false }
        return previous.restrictsToNetworkInterface != next.restrictsToNetworkInterface
            || previous.networkInterface != next.networkInterface
    }

    /// Applies a saved change of Network Adapter or Only Listen on This
    /// Adapter. `serverAlreadyRestarted` skips a second restart when the same
    /// save also changed the port or exposure.
    func applyNetworkAdapterChange(from previous: ServerConfiguration, serverAlreadyRestarted: Bool) async {
        guard isRunning, !serverAlreadyRestarted else { return }
        guard previous.networkInterface != configuration.networkInterface
            || previous.bindToNetworkInterface != configuration.bindToNetworkInterface
        else { return }
        if Self.networkAdapterChangeRequiresRestart(previous: previous, next: configuration) {
            await restartServer()
        } else {
            refreshNetworkAddress()
        }
    }

    /// Watches for adapters coming, going or changing address while the
    /// server is exposed, so the shown address stays current and a
    /// single-adapter listener follows its adapter.
    private func updateNetworkPathMonitor() {
        let wanted = isRunning && configuration.exposeToNetwork
        if wanted, networkChangeWatcher == nil {
            networkChangeWatcher = NetworkChangeWatcher { [weak self] in
                Task { @MainActor [weak self] in self?.scheduleNetworkChange() }
            }
        } else if !wanted, networkChangeWatcher != nil {
            networkChangeWatcher = nil
            networkChangeTask?.cancel()
            networkChangeTask = nil
        }
    }

    /// Debounced: Wi-Fi roaming and DHCP renewals report several path
    /// changes in a burst, and each would otherwise restart the server.
    private func scheduleNetworkChange() {
        networkChangeTask?.cancel()
        networkChangeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.handleNetworkChange()
        }
    }

    private func handleNetworkChange() async {
        // A restart reads the adapters before it binds; a change landing
        // after that read would otherwise be lost until the next one.
        if isRestarting {
            scheduleNetworkChange()
            return
        }
        guard isRunning, configuration.exposeToNetwork else { return }
        let plan = Self.listeningPlan(for: configuration, adapters: NetworkInterfaces.list())
        if plan.hosts != listeningHosts {
            MobileConnectLog.write(
                "server: network changed, listening on \(plan.hosts.joined(separator: ",")) instead of \(listeningHosts.joined(separator: ","))"
            )
            await restartServer()
        } else {
            localNetworkAddress = plan.displayAddress
            networkAdapterWarning = plan.unavailableAdapter.map(Self.unavailableAdapterMessage)
        }
    }

    private func refreshNetworkAddress() {
        guard isRunning else { return }
        let plan = Self.listeningPlan(for: configuration, adapters: NetworkInterfaces.list())
        localNetworkAddress = plan.displayAddress
        networkAdapterWarning = plan.unavailableAdapter.map(Self.unavailableAdapterMessage)
    }
}
