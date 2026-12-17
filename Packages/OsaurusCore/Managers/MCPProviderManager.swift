//
//  MCPProviderManager.swift
//  osaurus
//
//  Manages remote MCP provider connections and tool execution.
//

import AppKit
import Foundation
import MCP
import Network

/// Notification posted when provider connection status changes
extension Foundation.Notification.Name {
    static let mcpProviderStatusChanged = Foundation.Notification.Name("MCPProviderStatusChanged")
}

/// Manages all remote MCP provider connections
@MainActor
public final class MCPProviderManager: ObservableObject {
    public static let shared = MCPProviderManager()

    /// Current configuration
    @Published public private(set) var configuration: MCPProviderConfiguration

    /// Runtime state for each provider
    @Published public private(set) var providerStates: [UUID: MCPProviderState] = [:]

    /// Active MCP clients keyed by provider ID
    private var clients: [UUID: MCP.Client] = [:]

    /// Discovered MCP tools keyed by provider ID
    private var discoveredTools: [UUID: [MCP.Tool]] = [:]

    /// Registered tool instances keyed by provider ID
    private var registeredTools: [UUID: [MCPProviderTool]] = [:]

    /// In-flight connect attempt per provider; see `coalescedConnect`.
    private var inFlightConnects: [UUID: Task<Void, Error>] = [:]

    /// Host-resident stdio subprocess owners keyed by provider ID. Held so
    /// `disconnect(...)` can terminate them — the subprocess only stays
    /// alive while we hold the runner.
    private var hostStdioRunners: [UUID: MCPStdioHostRunner] = [:]

    /// Sandbox-resident stdio subprocess owners keyed by provider ID. Same
    /// lifecycle as `hostStdioRunners` but routed through the container.
    private var sandboxStdioRunners: [UUID: SandboxStdioRunner] = [:]

    // MARK: Per-agent credential variants
    //
    // The shared client per provider is built with the values saved for all
    // agents. An agent whose own value differs from the shared one for a key
    // the provider reads gets its own client, built on first use with that
    // agent's values, evicted when idle, when a value it was built with
    // changes, or when the provider has too many. Tool discovery always uses
    // the shared client.

    struct VariantKey: Hashable {
        let providerId: UUID
        let agentId: UUID
    }

    private struct Variant {
        let client: MCP.Client
        let fingerprint: String
        /// The store the values were read from; only its changes apply.
        let store: ObjectIdentifier
        var lastUsed: Date
    }

    private struct SharedFingerprint: Equatable {
        let fingerprint: String
        let store: ObjectIdentifier
    }

    private var variants: [VariantKey: Variant] = [:]
    private var variantConnects: [VariantKey: Task<MCP.Client, Error>] = [:]
    private var variantHostRunners: [VariantKey: MCPStdioHostRunner] = [:]
    private var variantSandboxRunners: [VariantKey: SandboxStdioRunner] = [:]
    private var variantSweepTask: Task<Void, Never>?
    /// Fingerprint of the all-agents values each shared client was built with.
    private var sharedFingerprints: [UUID: SharedFingerprint] = [:]
    /// A per-agent client unused this long is closed.
    var variantIdleTimeout: TimeInterval = 10 * 60
    /// Per-agent clients kept open for one provider; the least recently used
    /// one closes first.
    var maxVariantsPerProvider = 8

    private init() {
        self.configuration = MCPProviderConfigurationStore.load()

        // Initialize states for all providers
        for provider in configuration.providers {
            providerStates[provider.id] = MCPProviderState(providerId: provider.id)
        }

        registerRecoveryObservers()
        startNetworkRecoveryMonitor()
        NotificationCenter.default.addObserver(
            forName: .credentialsDidChange, object: nil, queue: .main
        ) { [weak self] note in
            let keys = Set(note.userInfo?["keys"] as? [String] ?? [])
            let store = note.object as? CredentialStore ?? .shared
            Task { @MainActor [weak self] in
                await self?.handleCredentialsChanged(keys: keys, store: store)
            }
        }
        // A changed default or agent session rebuilds the clients built with another.
        NotificationCenter.default.addObserver(
            forName: .signInSessionsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleCredentialsChanged(keys: [], store: .current)
            }
        }
    }

    // MARK: - Provider Management

    /// Add a new provider
    public func addProvider(_ provider: MCPProvider, token: String?) {
        configuration.add(provider)
        // KPI: a user-configured MCP tool provider. Only the transport kind
        // is captured — never the command, URL, or args.
        FeatureTelemetry.mcpProviderAdded(transport: provider.transport.rawValue)

        // Initialize state
        providerStates[provider.id] = MCPProviderState(providerId: provider.id)

        // Save the token off the main thread (SecItemAdd/SecItemUpdate can
        // block for seconds under securityd contention). The on-disk provider
        // record is persisted only after the keychain write lands, so an
        // interrupted add can never leave an enabled provider on disk without
        // its token, and auto-connect reads the fresh credential.
        let providerId = provider.id
        let shouldConnect = provider.enabled
        Keychain.performInBackground {
            var credentialsDurable = true
            if let token = token, !token.isEmpty {
                credentialsDurable = MCPCredentials.saveToken(token, provider: provider)
            }
            Task { @MainActor in
                MCPProviderManager.shared.finishCredentialStaging(
                    providerId: providerId,
                    credentialsDurable: credentialsDurable,
                    connect: shouldConnect
                )
            }
        }

        notifyStatusChanged()
    }

    /// Completion hop for `addProvider`/`updateProvider` credential staging:
    /// persists the provider record after its secrets are durable, surfaces a
    /// failed keychain write on the provider state (the in-memory session
    /// still works; relaunch durability is what failed), and kicks the
    /// requested connect.
    private func finishCredentialStaging(
        providerId: UUID,
        credentialsDurable: Bool,
        connect shouldConnect: Bool
    ) {
        if !credentialsDurable, !KeychainQueryHelpers.disablesKeychainForProcess {
            providerStates[providerId]?.lastError =
                "Could not save credentials to the Keychain — they may not survive relaunch."
            notifyStatusChanged()
        }
        MCPProviderConfigurationStore.save(configuration)
        if shouldConnect {
            Task {
                try? await connect(providerId: providerId)
            }
        }
    }

    /// Update an existing provider
    public func updateProvider(_ provider: MCPProvider, token: String?) {
        let wasConnected = providerStates[provider.id]?.isConnected ?? false
        // An attempt still running with the old settings must not win.
        inFlightConnects.removeValue(forKey: provider.id)?.cancel()

        // Disconnect if connected
        if wasConnected {
            disconnect(providerId: provider.id)
        }

        let previous = configuration.provider(id: provider.id)
        configuration.update(provider)

        // Update credentials off the main thread; persist the updated record
        // only after the keychain mutations land, and reconnect after both so
        // connect() reads the fresh token.
        let providerId = provider.id
        let shouldReconnect = wasConnected && provider.enabled
        let dropsOAuth = previous?.authType == .oauth && provider.authType != .oauth
        Keychain.performInBackground {
            var credentialsDurable = true
            // Update token if provided (empty string means clear token)
            if let token = token {
                credentialsDurable = MCPCredentials.saveToken(token, provider: provider)
            }

            // If the user switched away from OAuth, drop any cached tokens
            // for this provider.
            if dropsOAuth {
                MCPProviderKeychain.deleteOAuthTokens(for: providerId)
                MCPProviderKeychain.deleteOAuthClientSecret(for: providerId)
            }

            Task { @MainActor in
                MCPProviderManager.shared.finishCredentialStaging(
                    providerId: providerId,
                    credentialsDurable: credentialsDurable,
                    connect: shouldReconnect
                )
            }
        }

        notifyStatusChanged()
    }

    /// Remove a provider
    public func removeProvider(id: UUID) {
        // Disconnect first
        disconnect(providerId: id)

        // Remove from configuration (signs out OAuth). Its keys stay on the
        // Keys page; only this server's slot bindings are dropped.
        configuration.remove(id: id)
        MCPCredentials.forgetBindings(providerId: id)
        MCPProviderConfigurationStore.save(configuration)

        // Clean up state
        providerStates.removeValue(forKey: id)

        notifyStatusChanged()
    }

    /// Returns providers associated with a plugin id.
    public func providers(forPluginId pluginId: String) -> [MCPProvider] {
        configuration.providers.filter { $0.pluginId == pluginId }
    }

    /// Remove every provider installed by a plugin. Returns the number deleted.
    @discardableResult
    public func deleteByPluginId(_ pluginId: String) -> Int {
        let matches = providers(forPluginId: pluginId)
        for provider in matches {
            removeProvider(id: provider.id)
        }
        return matches.count
    }

    /// Set enabled state for a provider
    /// When enabled is true, automatically connects to the provider
    /// When enabled is false, disconnects from the provider
    public func setEnabled(_ enabled: Bool, for providerId: UUID) {
        configuration.setEnabled(enabled, for: providerId)
        MCPProviderConfigurationStore.save(configuration)

        if enabled {
            // Always auto-connect when toggled ON
            Task {
                try? await connect(providerId: providerId)
            }
        } else {
            disconnect(providerId: providerId)
        }

        notifyStatusChanged()
    }

    // MARK: - Connection Management

    /// Connect to a provider
    public func connect(providerId: UUID) async throws {
        guard let provider = configuration.provider(id: providerId) else {
            throw MCPProviderError.providerNotFound
        }
        try await coalescedConnect(provider: provider)
    }

    /// One connect per provider at a time. A second caller (add-flow connect
    /// racing a manual Connect, a recovery sweep, or a tool call's reconnect)
    /// awaits the in-flight attempt instead of starting another: a parallel
    /// attempt would replace the first one's client and tear down its
    /// session, failing both with "Client disconnected".
    private func coalescedConnect(provider: MCPProvider) async throws {
        let providerId = provider.id
        if let inFlight = inFlightConnects[providerId] {
            return try await inFlight.value
        }
        let attempt = Task { @MainActor in
            try await self.performConnect(provider: provider, allowOAuthRetry: true)
        }
        inFlightConnects[providerId] = attempt
        defer {
            if inFlightConnects[providerId] == attempt {
                inFlightConnects[providerId] = nil
            }
        }
        try await attempt.value
    }

    private func performConnect(provider: MCPProvider, allowOAuthRetry: Bool) async throws {
        let providerId = provider.id

        guard provider.enabled else {
            throw MCPProviderError.providerDisabled
        }

        // Update state to connecting
        var state = providerStates[providerId] ?? MCPProviderState(providerId: providerId)
        state.isConnecting = true
        state.lastError = nil
        // Clear any stale "needs auth" state from a prior attempt — we'll re-set it below
        // if this attempt also surfaces a 401.
        state.requiresAuth = false
        state.resourceMetadataURL = nil
        providerStates[providerId] = state

        // Held outside the do/catch so the failure path can tear the
        // half-connected client down. Without this, a failed HTTP connect
        // leaked the transport's URLSession — and, with streaming enabled,
        // the SDK's SSE retry loop kept reconnecting forever with stale
        // credentials because nobody ever called `disconnect()`.
        var attemptClient: MCP.Client?

        do {
            // Create authenticated transport
            let transport = try await createTransport(for: provider)

            // Create MCP client
            let client = MCP.Client(
                name: "Osaurus",
                version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
                capabilities: Self.clientCapabilities
            )
            attemptClient = client
            await Self.installElicitationHandling(on: client, providerName: provider.name)

            // Connect under a timeout. Without this, a stdio subprocess that
            // spawned successfully but never speaks MCP would leave the card
            // stuck on "Connecting…" indefinitely. `discoverTools` already
            // uses `withTimeout` for the second leg of the handshake — we
            // mirror that for the first.
            try await withTimeout(seconds: provider.discoveryTimeout) {
                _ = try await client.connect(transport: transport)
            }
            try Task.checkCancellation()

            // Store client, tearing down any client we're replacing (a
            // connect on an already-connected provider must not leak the
            // old transport's URLSession / SSE loop).
            if let replaced = clients[providerId], replaced !== client {
                Task.detached { await replaced.disconnect() }
            }
            clients[providerId] = client
            sharedFingerprints[providerId] = SharedFingerprint(
                fingerprint: await Self.credentialFingerprint(provider, agentId: nil),
                store: ObjectIdentifier(CredentialStore.current))

            await registerClientNotificationHandlers(client: client, providerId: providerId)

            // Discover tools
            try await discoverTools(for: providerId, client: client, provider: provider)
            try Task.checkCancellation()

            // Update state to connected (re-read state since discoverTools modified it)
            if var updatedState = providerStates[providerId] {
                updatedState.isConnecting = false
                updatedState.isConnected = true
                updatedState.lastConnectedAt = Date()
                updatedState.lastError = nil
                updatedState.requiresAuth = false
                updatedState.resourceMetadataURL = nil
                updatedState.lastFailureWasTransient = false
                providerStates[providerId] = updatedState
                print(
                    "[Osaurus] MCP Provider '\(provider.name)': Connected with \(updatedState.discoveredToolCount) tools"
                )
            }
            notifyStatusChanged()

        } catch {
            // Superseded by `disconnect` (explicit reconnect, credential
            // change): drop only this attempt's client and leave provider
            // state to whoever replaced it.
            if Task.isCancelled {
                if let attemptClient {
                    if clients[providerId] === attemptClient {
                        clients.removeValue(forKey: providerId)
                        if let tools = registeredTools.removeValue(forKey: providerId) {
                            ToolRegistry.shared.unregister(names: tools.map { $0.name })
                        }
                    }
                    Task.detached { await attemptClient.disconnect() }
                }
                throw CancellationError()
            }
            var thrownError: Error = error
            if let preflight = error as? OAuthTokenPreflightError {
                // OAuth token preflight failed before any MCP request was sent.
                // Do not re-probe or re-attempt refresh here (doing so would
                // retry a revoked refresh token or mask the real OAuth error).
                switch preflight {
                case .signInRequired:
                    state.requiresAuth = true
                    state.lastError = "Sign in required"
                    state.lastFailureWasTransient = false
                    thrownError = MCPProviderError.connectionFailed("Sign in required")
                case .missingRefreshToken:
                    state.requiresAuth = true
                    state.lastError = "Session expired — please sign in again."
                    state.lastFailureWasTransient = false
                    thrownError = MCPProviderError.connectionFailed("Session expired — please sign in again")
                case .refreshFailed(let underlying, let permanent):
                    state.requiresAuth = permanent
                    state.lastError =
                        permanent
                        ? "Session expired — please sign in again."
                        : "Could not refresh OAuth tokens: \(underlying.localizedDescription)"
                    state.lastFailureWasTransient = !permanent && Self.isTransientOAuthRefreshError(underlying)
                    thrownError = MCPProviderError.connectionFailed(
                        "Could not refresh OAuth tokens: \(underlying.localizedDescription)"
                    )
                }
            } else {
                // Stdio transports talk to a local subprocess, not an HTTP server,
                // so there's no 401 to probe — the error is either a spawn
                // failure or a protocol mismatch.
                let authFailure: MCPAuthFailureProbeResult? =
                    provider.transport == .http
                    ? await probeAuthFailure(for: provider)
                    : nil

                if let authFailure {
                    // Try one refresh+retry for OAuth providers when we already have tokens.
                    // Off the main actor: the Keychain read blocks on securityd XPC + decrypt.
                    let session = MCPCredentials.signInSession(provider, agentId: provider.credentialAgentId)?
                        .keychainSession
                    if allowOAuthRetry,
                        provider.authType == .oauth,
                        let tokens = await Task.detached(
                            priority: .userInitiated,
                            operation: { MCPProviderKeychain.getOAuthTokens(for: providerId, session: session) }
                        ).value,
                        tokens.refreshToken?.isEmpty == false
                    {
                        do {
                            _ = try await MCPOAuthService.refresh(provider: provider, tokens: tokens, session: session)
                            // Re-enter without retry budget so we can't loop.
                            try await performConnect(provider: provider, allowOAuthRetry: false)
                            return
                        } catch {
                            let safeDetail = MCPProviderProbeRedactor.safeDiagnosticFragment(
                                error.localizedDescription
                            )
                            print(
                                "[Osaurus] MCP Provider '\(provider.name)': OAuth retry refresh failed - \(safeDetail)"
                            )
                            if MCPOAuthService.isPermanentAuthFailure(error) {
                                if let session {
                                    MCPProviderKeychain.deleteOAuthTokens(for: providerId, session: session)
                                } else {
                                    handlePermanentOAuthFailure(providerId: providerId)
                                }
                            }
                            // Fall through and surface the original auth challenge.
                        }
                    }

                    state.requiresAuth = true
                    state.resourceMetadataURL = authFailure.challenge?.resourceMetadataURL
                    state.lastError = MCPAuthFailureProbe.failureDescription(
                        authType: provider.authType,
                        probe: authFailure
                    )
                } else {
                    state.lastError = error.localizedDescription
                }

                // An auth challenge is terminal (requires sign-in); everything
                // else is classified so the launch/network/wake/activation
                // recovery paths know whether a retry can help.
                state.lastFailureWasTransient =
                    authFailure == nil && Self.isTransientConnectError(error)
            }

            state.isConnecting = false
            state.isConnected = false
            state.discoveredToolCount = 0
            state.discoveredToolNames = []
            state.discoveredToolSummaries = []
            providerStates[providerId] = state

            // Unregister any tools that were registered before the failure.
            // A failed initial/reconnect attempt leaves no executable client,
            // so active sessions must also discard any frozen schemas.
            if let tools = registeredTools[providerId] {
                ToolRegistry.shared.unregister(names: tools.map { $0.name })
            }

            // Clean up local state. The half-connected client from THIS
            // attempt must be disconnected explicitly so its transport
            // invalidates the URLSession and stops any SSE retry loop.
            let staleClient = clients.removeValue(forKey: providerId)
            var teardown: [MCP.Client] = []
            if let attemptClient { teardown.append(attemptClient) }
            if let staleClient, staleClient !== attemptClient { teardown.append(staleClient) }
            for client in teardown {
                Task.detached { await client.disconnect() }
            }
            discoveredTools.removeValue(forKey: providerId)
            registeredTools.removeValue(forKey: providerId)
            await publishToolCatalogChanged()
            // Stdio subprocesses might have been spawned successfully even
            // though the MCP handshake failed — make sure we don't leak them.
            stopStdioRunners(for: providerId)

            print("[Osaurus] MCP Provider '\(provider.name)': Connection failed - \(thrownError)")
            notifyStatusChanged()
            throw thrownError
        }
    }

    /// Disconnect from a provider
    public func disconnect(providerId: UUID) {
        inFlightConnects.removeValue(forKey: providerId)?.cancel()

        // Unregister tools
        if let tools = registeredTools[providerId] {
            let toolNames = tools.map { $0.name }
            ToolRegistry.shared.unregister(names: toolNames)
        }

        // Clean up. HTTP transports must be disconnected explicitly:
        // dropping the reference alone never invalidates the transport's
        // URLSession, and with streaming enabled the SDK's SSE retry loop
        // keeps reconnecting every few seconds forever.
        if let client = clients.removeValue(forKey: providerId) {
            Task.detached { await client.disconnect() }
        }
        discoveredTools.removeValue(forKey: providerId)
        registeredTools.removeValue(forKey: providerId)
        sharedFingerprints.removeValue(forKey: providerId)

        // Tear down any stdio subprocesses owned by this provider.
        stopStdioRunners(for: providerId)
        evictVariants { $0.providerId == providerId }

        // Update state
        if var state = providerStates[providerId] {
            state.isConnected = false
            state.isConnecting = false
            state.discoveredToolCount = 0
            state.discoveredToolNames = []
            state.discoveredToolSummaries = []
            // Disconnecting clears any "needs auth" flag; the next connect attempt
            // will re-detect it if the server still demands sign-in.
            state.requiresAuth = false
            state.resourceMetadataURL = nil
            providerStates[providerId] = state
        }

        if let provider = configuration.provider(id: providerId) {
            print("[Osaurus] MCP Provider '\(provider.name)': Disconnected")
        }

        scheduleToolCatalogChanged()
        notifyStatusChanged()
    }

    /// Reconnect to a provider
    public func reconnect(providerId: UUID) async throws {
        disconnect(providerId: providerId)
        try await connect(providerId: providerId)
    }

    /// Connect providers at app launch.
    ///
    /// Honors the per-provider "Auto-connect" setting: only providers the
    /// user left enabled AND auto-connect connect at launch — an enabled
    /// provider with auto-connect off stays dormant until connected
    /// explicitly, matching `RemoteProviderManager`.
    ///
    /// Connects run concurrently: each provider already has its own
    /// discovery timeout, and one slow or unreachable MCP server must not
    /// delay every other provider (or, upstream, the remote model
    /// providers). Transient failures get bounded retry; the network / wake /
    /// activation recovery sweeps handle anything that outlives the budget.
    public func connectEnabledProviders() async {
        await withTaskGroup(of: Void.self) { group in
            for provider in configuration.autoConnectProviders {
                let providerId = provider.id
                let providerName = provider.name
                group.addTask {
                    await self.connectProviderWithTransientRetry(
                        providerId: providerId, providerName: providerName)
                }
            }
        }
    }

    /// Total attempts (including the first) for a launch-time connect.
    static let connectMaxAttempts = 3
    /// Base delay for exponential backoff between connect retries.
    static let connectRetryBaseDelay: TimeInterval = 1.0

    /// Test seam: replaces the real backoff sleep so retry tests don't wait
    /// on wall-clock time.
    var testRetrySleepOverride: (@MainActor (TimeInterval) async -> Void)?

    /// Test seam: when set, used in place of the real `connect(providerId:)`
    /// by the launch/recovery paths so orchestration tests don't open
    /// network connections.
    var testConnectOverride: (@MainActor (UUID) async throws -> Void)?
    /// Test seam: replaces the HTTP/stdio transport a real connect builds.
    var testTransportFactory: (@MainActor (MCPProvider) async throws -> any MCP.Transport)?
    /// Test seam: per-provider transport factories, checked before
    /// `testTransportFactory` so concurrently running suites don't collide.
    var testTransportFactories: [UUID: @MainActor (MCPProvider) async throws -> any MCP.Transport] = [:]

    /// Connect one provider with bounded retry on *transient* failures
    /// (offline at launch, DNS not up yet, handshake timeout). Terminal
    /// failures — auth challenges, bad config, protocol mismatch — stop
    /// immediately because a retry cannot fix them.
    private func connectProviderWithTransientRetry(
        providerId: UUID,
        providerName: String,
        maxAttempts: Int = MCPProviderManager.connectMaxAttempts
    ) async {
        let attempts = max(1, maxAttempts)
        for attempt in 1 ... attempts {
            do {
                if let testConnectOverride {
                    try await testConnectOverride(providerId)
                } else {
                    try await connect(providerId: providerId)
                }
                return
            } catch {
                let transient =
                    Self.isTransientConnectError(error)
                    && providerStates[providerId]?.requiresAuth != true
                guard transient, attempt < attempts else {
                    print("[Osaurus] Failed to auto-connect to '\(providerName)': \(error)")
                    return
                }
                let delay = Self.connectRetryBaseDelay * pow(2.0, Double(attempt - 1))
                if let testRetrySleepOverride {
                    await testRetrySleepOverride(delay)
                } else {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                // Another path (manual connect, OAuth sign-in) may have
                // connected while we waited — don't pile on a duplicate.
                if providerStates[providerId]?.isConnected == true { return }
            }
        }
    }

    /// Whether a connect error is worth retrying. Transient = network loss /
    /// timeout / DNS / TLS and the handshake/discovery timeout. Terminal =
    /// auth challenges, spawn failures, protocol errors, plus anything
    /// unrecognized (a tight retry loop must not hammer those).
    static func isTransientConnectError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .timedOut, .networkConnectionLost,
                .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                .secureConnectionFailed, .resourceUnavailable, .badServerResponse:
                return true
            default:
                return false
            }
        }
        if let providerError = error as? MCPProviderError, case .timeout = providerError {
            return true
        }
        return false
    }

    static func isTransientOAuthRefreshError(_ error: Error) -> Bool {
        if case MCPOAuthError.transport = error {
            return true
        }
        if case MCPOAuthError.tokenRequestFailed(let code, _) = error {
            return code == 408 || code == 429 || (500 ... 599).contains(code)
        }
        return isTransientConnectError(error)
    }

    // MARK: - Transient-failure recovery
    //
    // Mirrors `RemoteProviderManager`'s recovery machinery: providers whose
    // last connect failed transiently are reconnected on the network
    // recovery edge (and first satisfied baseline), on wake from sleep, and
    // on app re-activation — without the user toggling anything.

    nonisolated(unsafe) private var networkPathMonitor: NWPathMonitor?
    /// Last observed satisfied-ness; reconnect sweeps fire on the
    /// unsatisfied → satisfied edge and on the very first satisfied
    /// observation (providers can fail transiently before the monitor
    /// produces its baseline at launch).
    private var lastNetworkPathWasSatisfied: Bool?  // swiftlint:disable:this discouraged_optional_boolean
    private var networkRecoveryTask: Task<Void, Never>?

    /// Test seam: shrink the recovery settle delay so sweep tests don't wait
    /// on wall-clock time.
    var testNetworkRecoverySettleDelayOverride: TimeInterval?

    private func registerRecoveryObservers() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.reconnectTransientlyFailedProviders()
            }
        }
        // Wake is a recovery opportunity: connects that failed as the machine
        // slept (or right before) are transient by nature. NSWorkspace posts
        // wake through its own notification center, not `.default`.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleTransientRecoverySweep()
            }
        }
    }

    private func startNetworkRecoveryMonitor() {
        let monitor = NWPathMonitor()
        networkPathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.handleNetworkPathUpdate(satisfied: satisfied)
            }
        }
        monitor.start(queue: DispatchQueue(label: "ai.osaurus.mcp.pathmonitor"))
    }

    /// Internal (not private) so tests can drive connectivity edges without
    /// a real `NWPath`.
    func handleNetworkPathUpdate(satisfied: Bool) {
        defer { lastNetworkPathWasSatisfied = satisfied }
        guard satisfied, lastNetworkPathWasSatisfied != true else { return }
        scheduleTransientRecoverySweep()
    }

    /// Schedule a debounced sweep reconnecting transiently-failed providers.
    func scheduleTransientRecoverySweep() {
        networkRecoveryTask?.cancel()
        let settleDelay = testNetworkRecoverySettleDelayOverride ?? 2.0
        networkRecoveryTask = Task { [weak self] in
            // Give routing/DNS a moment to settle after the path flips; an
            // immediate connect after wake often fails on stale DNS.
            try? await Task.sleep(nanoseconds: UInt64(settleDelay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.reconnectTransientlyFailedProviders()
        }
    }

    /// Reconnect every enabled auto-connect provider whose last failure was
    /// transient and which isn't connected, mid-connect, or waiting on a
    /// sign-in. Each `connect` re-evaluates state so concurrent triggers
    /// stay idempotent.
    func reconnectTransientlyFailedProviders() async {
        for provider in configuration.autoConnectProviders {
            guard !Task.isCancelled else { return }
            let state = providerStates[provider.id]
            guard state?.isConnected != true, state?.isConnecting != true,
                state?.lastFailureWasTransient == true, state?.requiresAuth != true
            else { continue }
            if let testConnectOverride {
                try? await testConnectOverride(provider.id)
            } else {
                try? await connect(providerId: provider.id)
            }
        }
    }

    /// Await the in-flight recovery sweep, if any. Test-only.
    func _testAwaitNetworkRecoverySweep() async {
        await networkRecoveryTask?.value
    }

    // MARK: - Test Helpers

    /// Add providers to the in-memory configuration without touching disk,
    /// Keychain, or the network. Test-only.
    func _testInstallProviders(_ providers: [MCPProvider]) {
        for provider in providers {
            configuration.add(provider)
            if providerStates[provider.id] == nil {
                providerStates[provider.id] = MCPProviderState(providerId: provider.id)
            }
        }
    }

    /// Mutate a test-installed provider's runtime state. Test-only.
    func _testSetState(_ state: MCPProviderState, for id: UUID) {
        providerStates[id] = state
    }

    /// Tear down test providers and reset seams/recovery state so each test
    /// starts clean. Test-only.
    func _testRemoveProviders(ids: [UUID]) {
        configuration.providers.removeAll { ids.contains($0.id) }
        for id in ids {
            providerStates.removeValue(forKey: id)
        }
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        lastNetworkPathWasSatisfied = nil
        testConnectOverride = nil
        testRetrySleepOverride = nil
        testNetworkRecoverySettleDelayOverride = nil
    }

    /// Disconnect from all providers
    public func disconnectAll() {
        for providerId in clients.keys {
            disconnect(providerId: providerId)
        }
        evictVariants { _ in true }
    }

    /// Quit-path teardown: disconnect every provider AND await each stdio
    /// subprocess owner's `stop()` so child `Process`es are reaped instead
    /// of orphaned. `disconnectAll()` only fire-and-forgets the runner stops
    /// (fine for an interactive disconnect, but at quit the app can exit
    /// before those detached tasks run). We snapshot + detach the runners
    /// first so the synchronous `disconnect` path below doesn't double-stop
    /// them, then await the real teardown.
    public func shutdownAllStdioRunners() async {
        let hostRunners = Array(hostStdioRunners.values) + Array(variantHostRunners.values)
        let sandboxRunners = Array(sandboxStdioRunners.values) + Array(variantSandboxRunners.values)
        hostStdioRunners.removeAll()
        sandboxStdioRunners.removeAll()
        variantHostRunners.removeAll()
        variantSandboxRunners.removeAll()

        disconnectAll()

        for runner in hostRunners {
            await runner.stop()
        }
        for runner in sandboxRunners {
            await runner.stop()
        }
    }

    // MARK: - Tool Execution

    /// Execute a tool on a provider.
    ///
    /// Remote streamable-HTTP servers expire their `Mcp-Session-Id` after
    /// idle periods or restarts, and OAuth access tokens baked into the
    /// transport at connect time go stale. Both used to strand the provider
    /// in a "Connected" state whose every tool call failed until the user
    /// manually reconnected. We now reconnect once (which rebuilds the
    /// transport with fresh auth and a fresh session) and retry the call.
    public func executeTool(
        providerId: UUID, toolName: String, argumentsJSON: String, exposedToolName: String? = nil
    ) async throws -> String {
        guard let provider = configuration.provider(id: providerId) else {
            throw MCPProviderError.providerNotFound
        }

        // An agent whose values differ from the shared ones for a key this
        // server reads calls through a client built with its values.
        var variantAgent: UUID?
        var variantFingerprint = ""
        if let agentId = ChatExecutionContext.usesSharedKeysOnly ? nil : ChatExecutionContext.currentAgentId,
            MCPCredentials.agentHasOverride(provider, agentId: agentId)
        {
            let agentPrint = await Self.credentialFingerprint(provider, agentId: agentId)
            if agentPrint != (await Self.credentialFingerprint(provider, agentId: nil)) {
                variantAgent = agentId
                variantFingerprint = agentPrint
            } else {
                evictVariants { $0 == VariantKey(providerId: providerId, agentId: agentId) }
            }
        }

        // A missing client on an enabled provider (transient connect failure
        // at launch, earlier session loss) is recoverable — reconnect instead
        // of failing the model's tool call outright.
        if variantAgent == nil, clients[providerId] == nil, provider.enabled {
            try await coalescedConnect(provider: provider)
        }
        let client: MCP.Client
        if let variantAgent {
            guard provider.enabled else { throw MCPProviderError.providerDisabled }
            client = try await variantClient(for: provider, agentId: variantAgent, fingerprint: variantFingerprint)
        } else {
            guard let shared = clients[providerId] else {
                throw MCPProviderError.notConnected
            }
            client = shared
        }

        let arguments = try MCPProviderTool.convertArgumentsToMCPValues(argumentsJSON)
        let timeout = provider.toolCallTimeout

        // Activity log: every MCP tool call is an interaction with a server
        // outside this process (a remote HTTP server, or a local stdio
        // subprocess). Capture attribution on the caller's task and log one
        // row per call with the outcome, whichever way it ends.
        let activity = MCPActivityLogger.Call(
            provider: provider,
            toolName: toolName,
            exposedToolName: exposedToolName,
            argumentsJSON: argumentsJSON,
            attribution: InsightsService.ActivityAttribution.current()
        )

        // Run the network call off MainActor so it doesn't block the UI thread.
        let result: MCP.CallTool.Result
        do {
            do {
                result = try await Self.callMCPTool(
                    client: client,
                    toolName: toolName,
                    arguments: arguments,
                    timeout: timeout,
                    progressHardCap: provider.progressHardCap
                )
            } catch let error where Self.isRecoverableSessionError(error) {
                if let variantAgent {
                    evictVariants { $0 == VariantKey(providerId: providerId, agentId: variantAgent) }
                    let fresh = try await variantClient(for: provider, agentId: variantAgent)
                    result = try await Self.callMCPTool(
                        client: fresh, toolName: toolName, arguments: arguments, timeout: timeout)
                } else {
                    result = try await reconnectAndRetry(
                        provider: provider, providerId: providerId, toolName: toolName,
                        arguments: arguments, timeout: timeout)
                }
            }
        } catch {
            if provider.authType == .oauth, Self.isForbiddenError(error) {
                let stepUp = await recordScopeStepUp(for: provider)
                activity.finish(.failure(stepUp))
                throw stepUp
            }
            if Self.isAuthRequiredError(error) {
                let signIn = await recordAuthRequired(for: provider)
                activity.finish(.failure(signIn))
                throw signIn
            }
            activity.finish(.failure(error))
            throw error
        }

        if result.isError == true {
            let errorText = result.content.compactMap { item -> String? in
                if case .text(let text, _, _) = item { return text }
                return nil
            }.joined(separator: "\n")
            let error = MCPProviderError.toolExecutionFailed(errorText.isEmpty ? "Tool returned error" : errorText)
            activity.finish(.failure(error))
            throw error
        }

        let prepared = try await MCPProviderTool.prepareMCPContent(
            result.content,
            structuredContent: result.structuredContent,
            toolName: exposedToolName ?? toolName
        )
        activity.finish(.success(prepared))
        return prepared
    }

    /// One reconnect + one retry for a stale session (see
    /// `isRecoverableSessionError`). Split out of `executeTool` so the
    /// activity-log wrapper sees a single success/failure.
    private func reconnectAndRetry(
        provider: MCPProvider,
        providerId: UUID,
        toolName: String,
        arguments: [String: MCP.Value],
        timeout: TimeInterval
    ) async throws -> MCP.CallTool.Result {
        if var reconnectState = providerStates[providerId] {
            reconnectState.isAutoReconnecting = true
            providerStates[providerId] = reconnectState
            notifyStatusChanged()
        }
        defer {
            if var finished = providerStates[providerId] {
                finished.isAutoReconnecting = false
                providerStates[providerId] = finished
            }
        }
        // One reconnect + one retry; the rebuilt transport carries fresh
        // OAuth/bearer credentials and negotiates a new session. If the
        // reconnect fails we surface the reconnect error (it is the more
        // actionable one: auth required, server down, ...).
        try await coalescedConnect(provider: provider)
        guard let freshClient = clients[providerId] else {
            throw MCPProviderError.notConnected
        }
        if var reconnected = providerStates[providerId] {
            reconnected.lastAutoReconnectAt = Date()
            providerStates[providerId] = reconnected
            notifyStatusChanged()
        }
        return try await Self.callMCPTool(
            client: freshClient,
            toolName: toolName,
            arguments: arguments,
            timeout: timeout,
            progressHardCap: provider.progressHardCap
        )
    }

    // MARK: - Per-agent variants

    /// Hash of the credential values `provider` reads for `agentId`, read
    /// off the main actor (values may come from the Keychain).
    nonisolated static func credentialFingerprint(
        _ provider: MCPProvider, agentId: UUID?, store: CredentialStore = .current
    ) async -> String {
        await Task.detached(priority: .userInitiated) {
            CredentialStore.$taskLocalStore.withValue(store) {
                MCPCredentials.fingerprint(provider, agentId: agentId)
            }
        }.value
    }

    /// The client `agentId` uses for `provider`: reused while the values it
    /// was built with are unchanged, otherwise rebuilt.
    func variantClient(
        for provider: MCPProvider, agentId: UUID, fingerprint known: String? = nil
    ) async throws -> MCP.Client {
        let key = VariantKey(providerId: provider.id, agentId: agentId)
        let fingerprint: String
        if let known {
            fingerprint = known
        } else {
            fingerprint = await Self.credentialFingerprint(provider, agentId: agentId)
        }
        if let existing = variants[key] {
            if existing.fingerprint == fingerprint {
                variants[key]?.lastUsed = Date()
                return existing.client
            }
            evictVariants { $0 == key }
        }
        if let inFlight = variantConnects[key] {
            return try await inFlight.value
        }
        var scoped = provider
        scoped.credentialAgentId = agentId
        let attempt = Task { @MainActor in
            try await self.connectVariant(scoped, key: key, fingerprint: fingerprint)
        }
        variantConnects[key] = attempt
        defer {
            if variantConnects[key] == attempt { variantConnects[key] = nil }
        }
        return try await attempt.value
    }

    private func connectVariant(_ provider: MCPProvider, key: VariantKey, fingerprint: String) async throws
        -> MCP.Client
    {
        let transport: any MCP.Transport
        do {
            transport = try await createTransport(for: provider)
        } catch let preflight as OAuthTokenPreflightError {
            throw MCPProviderError.connectionFailed(preflight.localizedDescription)
        }
        let client = MCP.Client(
            name: "Osaurus",
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
            capabilities: Self.clientCapabilities
        )
        await Self.installElicitationHandling(on: client, providerName: provider.name)
        await Self.routeProgressNotifications(from: client)
        do {
            try await withTimeout(seconds: provider.discoveryTimeout) {
                _ = try await client.connect(transport: transport)
            }
            try Task.checkCancellation()
        } catch {
            Task.detached { await client.disconnect() }
            stopVariantRunners(key)
            throw error
        }
        variants[key] = Variant(
            client: client, fingerprint: fingerprint, store: ObjectIdentifier(CredentialStore.current), lastUsed: Date())
        evictLeastRecentlyUsedVariants(providerId: key.providerId)
        scheduleVariantSweep()
        return client
    }

    /// Keeps at most `maxVariantsPerProvider` per-agent clients for a provider.
    func evictLeastRecentlyUsedVariants(providerId: UUID) {
        let open = variants.filter { $0.key.providerId == providerId }
        guard open.count > maxVariantsPerProvider else { return }
        let oldest = open.sorted { $0.value.lastUsed < $1.value.lastUsed }
            .prefix(open.count - maxVariantsPerProvider)
            .map(\.key)
        evictVariants { oldest.contains($0) }
    }

    /// Closes every per-agent client matching `predicate`.
    func evictVariants(where predicate: (VariantKey) -> Bool) {
        for key in Array(variants.keys) where predicate(key) {
            if let variant = variants.removeValue(forKey: key) {
                let client = variant.client
                Task.detached { await client.disconnect() }
            }
            stopVariantRunners(key)
        }
        for key in Array(variantConnects.keys) where predicate(key) {
            variantConnects.removeValue(forKey: key)?.cancel()
            stopVariantRunners(key)
        }
    }

    private func stopVariantRunners(_ key: VariantKey) {
        if let runner = variantHostRunners.removeValue(forKey: key) {
            Task { await runner.stop() }
        }
        if let runner = variantSandboxRunners.removeValue(forKey: key) {
            Task { await runner.stop() }
        }
    }

    private func scheduleVariantSweep() {
        guard variantSweepTask == nil else { return }
        variantSweepTask = Task { @MainActor [weak self] in
            while let self, !self.variants.isEmpty, !Task.isCancelled {
                let interval = max(1, min(60, self.variantIdleTimeout / 2))
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                self.sweepIdleVariants()
            }
            self?.variantSweepTask = nil
        }
    }

    func sweepIdleVariants(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-variantIdleTimeout)
        let idle = Set(variants.filter { $0.value.lastUsed < cutoff }.map(\.key))
        evictVariants { idle.contains($0) }
    }

    /// A changed credential closes the per-agent clients built with it and
    /// rebuilds a connected shared client whose values changed. Only clients
    /// built from `store` are affected.
    func handleCredentialsChanged(keys: Set<String>, store: CredentialStore = .current) async {
        let storeId = ObjectIdentifier(store)
        for key in Array(variants.keys) where variants[key]?.store == storeId {
            guard let provider = configuration.provider(id: key.providerId) else {
                evictVariants { $0 == key }
                continue
            }
            guard keys.isEmpty || !keys.isDisjoint(with: MCPCredentials.boundKeys(provider, store: store)) else {
                continue
            }
            let fresh = await Self.credentialFingerprint(provider, agentId: key.agentId, store: store)
            if variants[key]?.fingerprint != fresh { evictVariants { $0 == key } }
        }
        for (providerId, built) in sharedFingerprints where built.store == storeId {
            guard let provider = configuration.provider(id: providerId),
                keys.isEmpty || !keys.isDisjoint(with: MCPCredentials.boundKeys(provider, store: store))
            else { continue }
            let fresh = await Self.credentialFingerprint(provider, agentId: nil, store: store)
            guard fresh != built.fingerprint, sharedFingerprints[providerId] == built,
                providerStates[providerId]?.isConnected == true
            else { continue }
            disconnect(providerId: providerId)
            try? await CredentialStore.$taskLocalStore.withValue(store) {
                try await connect(providerId: providerId)
            }
        }
    }

    /// Test-only view of the per-agent clients.
    func _testVariantKeys() -> Set<VariantKey> { Set(variants.keys) }

    /// True when a tool-call failure indicates the connection/session is
    /// stale (expired `Mcp-Session-Id`, expired auth token, closed
    /// transport) rather than a failure of the tool itself. These are the
    /// cases where the request was rejected before execution, so a single
    /// reconnect + retry is safe (no double-execution risk). Timeouts are
    /// deliberately excluded: the server may have executed the tool.
    ///
    /// The MCP SDK exposes these conditions only as `internalError`
    /// message strings, so we match the exact strings it produces
    /// (`HTTPClientTransport.processHTTPResponse` / `send`).
    nonisolated static func isRecoverableSessionError(_ error: Error) -> Bool {
        guard let mcpError = error as? MCPError else { return false }
        switch mcpError {
        case .connectionClosed:
            return true
        case .internalError(let message):
            guard let message else { return false }
            return message == "Session expired"
                || message == "Authentication required"
                || message == "Access forbidden"
                || message == "Transport not connected"
        default:
            return false
        }
    }

    /// The SDK reports any HTTP 403 as this string and drops the response
    /// headers, so the `insufficient_scope` challenge itself is not visible.
    nonisolated static func isForbiddenError(_ error: Error) -> Bool {
        guard case .internalError(let message)? = error as? MCPError else { return false }
        return message == "Access forbidden"
    }

    /// The SDK reports any HTTP 401 as this string. Reaching the caller means
    /// the reconnect retry (fresh token, new session) was refused too.
    nonisolated static func isAuthRequiredError(_ error: Error) -> Bool {
        guard case .internalError(let message)? = error as? MCPError else { return false }
        return message == "Authentication required"
    }

    static let authRequiredProviderMessage = "A tool call needs you to sign in to this service."

    nonisolated static func authRequiredToolMessage(providerName: String, authType: MCPProviderAuthType) -> String {
        let action =
            authType == .bearerToken
            ? "add a valid API token for \(providerName)"
            : "sign in to \(providerName)"
        return "\(providerName) requires sign-in for this tool (HTTP 401). Ask the user to \(action) "
            + "from Tools & MCP → Services, then call the tool again."
    }

    /// A tool call was refused with 401 after the reconnect retry. Servers
    /// such as Descrybe list tools anonymously but require sign-in to call
    /// them, so a provider saved with no auth can reach this state. Flag the
    /// provider so the card shows the right sign-in affordance; sign-in is
    /// never started silently because it opens a browser.
    private func recordAuthRequired(for provider: MCPProvider) async -> Error {
        let providerId = provider.id
        let probe = await probeAuthFailure(for: provider)
        var oauthAvailable = provider.authType == .oauth
        if provider.authType == .none, let url = URL(string: provider.url) {
            oauthAvailable =
                (try? await MCPOAuthDiscovery.shared.discover(
                    serverURL: url, hint: probe?.challenge?.resourceMetadataURL)) != nil
        }
        if var state = providerStates[providerId] {
            state.requiresAuth = true
            state.oauthAvailable = oauthAvailable
            if let resourceMetadataURL = probe?.challenge?.resourceMetadataURL {
                state.resourceMetadataURL = resourceMetadataURL
            }
            state.lastError = Self.authRequiredProviderMessage
            providerStates[providerId] = state
        }
        notifyStatusChanged()
        return MCPProviderError.toolExecutionFailed(
            Self.authRequiredToolMessage(providerName: provider.name, authType: provider.authType))
    }

    /// A tool call was refused with 403 even after a reconnect retry with a
    /// fresh token, so the session is valid but the grant does not cover the
    /// tool. Re-probe for a `scope=` hint, queue the merged scope set for the
    /// next sign-in, and flag the provider so the Sign In button appears.
    /// Re-authorization is never started silently: it opens a browser.
    private func recordScopeStepUp(for provider: MCPProvider) async -> Error {
        let providerId = provider.id
        let probe = await probeAuthFailure(for: provider)
        let granted = await Task.detached(priority: .userInitiated) {
            MCPProviderKeychain.getOAuthTokens(for: providerId)?.scope
        }.value
        let current = granted.map { MCPScopeStepUp.split($0) } ?? provider.oauth?.scopes ?? []
        let required = probe?.challenge?.scope.map { MCPScopeStepUp.split($0) } ?? []
        let scopes = MCPScopeStepUp.merged(current: current, required: required)

        if var state = providerStates[providerId] {
            state.requiresAuth = true
            state.stepUpScopes = scopes
            if let resourceMetadataURL = probe?.challenge?.resourceMetadataURL {
                state.resourceMetadataURL = resourceMetadataURL
            }
            state.lastError = MCPScopeStepUp.providerMessage
            providerStates[providerId] = state
        }
        notifyStatusChanged()
        return MCPProviderError.toolExecutionFailed(MCPScopeStepUp.toolMessage(providerName: provider.name))
    }

    /// Trampoline that runs the MCP network call outside MainActor isolation.
    /// Non-rejoining timeout (see `withTimeout`): a tool call the SDK cannot
    /// cancel is abandoned at the deadline instead of pinning the agent turn.
    /// Sent via `send` rather than `callTool` so the full result (including
    /// `structuredContent`) and the request id survive; on deadline or caller
    /// cancellation the server gets `notifications/cancelled` so it can stop.
    ///
    /// `timeout` is an idle budget: each `notifications/progress` for this
    /// call's token restarts it, up to `progressHardCap` (per provider) in total.
    nonisolated static func callMCPTool(
        client: MCP.Client,
        toolName: String,
        arguments: [String: MCP.Value],
        timeout: TimeInterval,
        progressHardCap: TimeInterval = MCPProvider.defaultProgressHardCap
    ) async throws -> MCP.CallTool.Result {
        let token = UUID().uuidString
        let toolCallId = ChatExecutionContext.currentToolCallId
        let clock = MCPActivityClock()
        MCPProgressRouter.shared.register(token: token) { params in
            clock.touch()
            if let toolCallId {
                MCPToolProgressRegistry.shared.update(toolCallId: toolCallId, params: params)
            }
        }
        let elicitationCall = MCPElicitationCoordinator.shared.beginCall(
            client: client,
            interactive: MCPElicitationCoordinator.currentTaskCanPrompt,
            clock: clock
        )
        defer {
            MCPProgressRouter.shared.unregister(token: token)
            MCPElicitationCoordinator.shared.endCall(elicitationCall)
            if let toolCallId { MCPToolProgressRegistry.shared.clear(toolCallId: toolCallId) }
        }

        let context = try await client.send(
            MCP.CallTool.request(
                .init(name: toolName, arguments: arguments, meta: Metadata(progressToken: .string(token)))
            )
        )
        let startedAt = Date()
        let work = Task { try await context.value }
        do {
            return try await valueWithActivityDeadline(
                idleTimeout: timeout,
                hardCap: progressHardCap,
                clock: clock,
                operationName: "MCP tool \(toolName)",
                work: work
            )
        } catch is DeadlineExceededError {
            notifyServerOfCancellation(
                client: client,
                requestID: context.requestID,
                reason: Self.deadlineReason(
                    elapsed: Date().timeIntervalSince(startedAt), idleTimeout: timeout, hardCap: progressHardCap)
            )
            throw MCPProviderError.timeout
        } catch is CancellationError {
            notifyServerOfCancellation(client: client, requestID: context.requestID, reason: "Cancelled by user")
            throw CancellationError()
        }
    }

    /// Cancellation reason for a tripped deadline: the total cap when the call
    /// ran that long (it kept reporting progress), otherwise the idle gap.
    nonisolated static func deadlineReason(
        elapsed: TimeInterval, idleTimeout: TimeInterval, hardCap: TimeInterval
    ) -> String {
        let cap = max(hardCap, idleTimeout)
        if elapsed >= cap - 1 {
            return "Reached the \(Int(cap / 60)) min limit for calls that report progress"
        }
        return "No progress for \(Int(idleTimeout))s"
    }

    /// Fire-and-forget `notifications/cancelled`. Cancellation is advisory in
    /// MCP; a failed notify must never replace the caller's own error.
    private nonisolated static func notifyServerOfCancellation(
        client: MCP.Client,
        requestID: MCP.ID,
        reason: String
    ) {
        Task.detached {
            try? await client.cancelRequest(requestID, reason: reason)
        }
    }

    // MARK: - Test Connection

    /// Spin up the same runner we'd use in production, complete an MCP
    /// handshake under a tight timeout, list the available tools, then
    /// tear everything down. Returns the tool count for the editor's
    /// success label. Stdio test runs are intentionally short-lived;
    /// the provider isn't persisted and no state is left behind.
    public func testStdioConnection(provider: MCPProvider) async throws -> Int {
        // Build the production transport; spawning a real subprocess is
        // the whole point — fake-test paths would miss PATH lookup, env
        // resolution, and protocol mismatches.
        let transport: any MCP.Transport
        do {
            transport = try await createStdioTransport(for: provider)
        } catch {
            // `createStdioTransport` retains the runner in
            // `hostStdioRunners` / `sandboxStdioRunners` on success but
            // we don't want a test attempt to register one — wipe both
            // before rethrowing.
            stopStdioRunners(for: provider.id)
            throw error
        }

        let client = MCP.Client(name: "Osaurus", version: "1.0.0")

        do {
            try await withTimeout(seconds: 10) {
                _ = try await client.connect(transport: transport)
            }
            let tools = try await withTimeout(seconds: 10) {
                try await client.listAllTools()
            }
            stopStdioRunners(for: provider.id)
            return tools.count
        } catch {
            stopStdioRunners(for: provider.id)
            throw error
        }
    }

    /// Tear down any stdio runners registered against `providerId`. Used
    /// by `testStdioConnection` so probe attempts don't leak subprocesses,
    /// and by `connect`'s catch path for the same reason.
    private func stopStdioRunners(for providerId: UUID) {
        if let runner = hostStdioRunners.removeValue(forKey: providerId) {
            Task { await runner.stop() }
        }
        if let runner = sandboxStdioRunners.removeValue(forKey: providerId) {
            Task { await runner.stop() }
        }
    }

    /// Test connection to a provider without persisting
    public func testConnection(url: String, token: String?, headers: [String: String]) async throws -> Int {
        guard let endpoint = URL(string: url) else {
            throw MCPProviderError.invalidURL
        }

        // Create temporary transport
        var allHeaders: [String: String] = headers
        if let token = token, !token.isEmpty {
            allHeaders["Authorization"] = "Bearer \(token)"
        }

        let transport = MCPHTTPTransportBuilder.makeTransport(
            endpoint: endpoint,
            headers: allHeaders,
            streaming: false,
            discoveryTimeout: 10,
            toolCallTimeout: 10
        )

        let client = MCP.Client(
            name: "Osaurus",
            version: "1.0.0"
        )

        // Probe clients are short-lived: always tear the transport down so
        // the test URLSession doesn't outlive the sheet that triggered it.
        do {
            // Connect
            _ = try await client.connect(transport: transport)

            // List tools to verify connection
            let tools = try await client.listAllTools()

            await client.disconnect()
            return tools.count
        } catch {
            await client.disconnect()
            throw error
        }
    }

    // MARK: - OAuth

    /// Run the OAuth sign-in flow for an existing provider, persist tokens + cached
    /// `MCPOAuthConfig`, and (optionally) trigger a reconnect.
    ///
    /// On success the provider is auto-enabled (a successful sign-in is an unambiguous
    /// signal of intent — most imported providers ship disabled so the user wouldn't
    /// see anything connect otherwise) and `connect(...)` runs unconditionally.
    ///
    /// On failure the error is recorded in `MCPProviderState.lastError` so the
    /// `ProviderCard` UI can surface it next to the Sign In button, then re-thrown
    /// so callers can also toast it.
    @discardableResult
    public func oauthSignIn(providerId: UUID, reconnect: Bool = true) async throws -> MCPOAuthSignInResult {
        guard var provider = configuration.provider(id: providerId) else {
            throw MCPProviderError.providerNotFound
        }

        // Use any cached resource_metadata hint from the last 401 to skip well-known
        // probing, and any step-up scopes from a refused tool call so the new grant
        // covers what the server asked for.
        let cachedState = providerStates[providerId]
        let stepUpScope = cachedState?.stepUpScopes.flatMap { $0.isEmpty ? nil : $0.joined(separator: " ") }
        let hint: MCPBearerChallenge? =
            (cachedState?.resourceMetadataURL != nil || stepUpScope != nil)
            ? MCPBearerChallenge(scope: stepUpScope, resourceMetadataURL: cachedState?.resourceMetadataURL)
            : nil

        // Make sure the provider record reflects the OAuth auth type *before* sign-in,
        // so any client_id we cache survives even if the user toggled the picker.
        if provider.authType != .oauth {
            provider.authType = .oauth
        }

        let result: MCPOAuthSignInResult
        do {
            result = try await MCPOAuthService.signIn(provider: provider, hint: hint, persist: true)
        } catch {
            // Surface the error to the UI so the orange "Sign in required" banner can
            // explain what went wrong, instead of looking like a no-op. We keep
            // `requiresAuth` set so the Sign In button stays available for retry.
            if var state = providerStates[providerId] {
                state.lastError = "Sign-in failed: \(error.localizedDescription)"
                providerStates[providerId] = state
            }
            notifyStatusChanged()
            throw error
        }

        // Persist refreshed config back into the provider record.
        provider.oauth = result.config
        // A successful Sign In is intent-to-use: enable the provider if it was
        // imported in the disabled state. Without this, every imported OAuth
        // provider would sit silently after sign-in and the user would have
        // to discover the toggle.
        let wasDisabled = !provider.enabled
        if wasDisabled {
            provider.enabled = true
        }
        configuration.update(provider)
        MCPProviderConfigurationStore.save(configuration)

        // Clear the "needs sign in" badge.
        if var state = providerStates[providerId] {
            state.requiresAuth = false
            state.resourceMetadataURL = nil
            state.stepUpScopes = nil
            state.lastError = nil
            providerStates[providerId] = state
        }
        notifyStatusChanged()

        // Reconnect unconditionally on success. The previous behaviour gated this on
        // `provider.enabled`, which never fired for imported providers (created
        // disabled) so the user thought Sign In did nothing.
        if reconnect {
            Task { try? await connect(providerId: providerId) }
        }
        return result
    }

    /// Signs a sign-in session in. The primary session is the sign-in made
    /// from Tools; any other keeps its tokens in its own Keychain account,
    /// so agents assigned it call the server as that account.
    public func oauthSignIn(providerId: UUID, session: SignInSession) async throws {
        guard session.service == .mcp(providerId) else { throw MCPProviderError.providerNotFound }
        guard let sessionId = session.keychainSession else {
            _ = try await oauthSignIn(providerId: providerId)
            return
        }
        guard var provider = configuration.provider(id: providerId) else { throw MCPProviderError.providerNotFound }
        let result = try await MCPOAuthService.signIn(provider: provider, hint: nil, persist: false)
        if !MCPProviderKeychain.saveOAuthTokens(result.tokens, for: providerId, session: sessionId),
            !KeychainQueryHelpers.disablesKeychainForProcess
        {
            throw MCPProviderError.connectionFailed("The Keychain didn't save the sign-in.")
        }
        // Every session refreshes with the provider's client; keep the one
        // this sign-in registered when the server had none yet.
        if provider.oauth?.clientId == nil {
            provider.oauth = result.config
            configuration.update(provider)
            MCPProviderConfigurationStore.save(configuration)
        }
        NotificationCenter.default.post(name: .signInSessionsDidChange, object: nil)
    }

    // MARK: - Private Helpers

    /// Branch on `provider.transport` and return the appropriate
    /// `MCP.Transport`. HTTP is the default path; stdio routes to either
    /// `MCPStdioHostRunner` or `SandboxStdioRunner` depending on the
    /// provider's `executionHost`. The runner is retained in the manager
    /// so `disconnect(...)` can stop the subprocess later.
    private func createTransport(for provider: MCPProvider) async throws -> any MCP.Transport {
        if let factory = testTransportFactories[provider.id] {
            return try await factory(provider)
        }
        if let testTransportFactory {
            return try await testTransportFactory(provider)
        }
        switch provider.transport {
        case .http:
            return try await createHTTPTransport(for: provider)
        case .stdio:
            return try await createStdioTransport(for: provider)
        }
    }

    /// Build a stdio transport for `provider` and start the backing subprocess.
    /// Whichever runner we use, we keep the strong reference so the process
    /// stays alive — without that the actor would be deallocated, the
    /// `FileDescriptor`s would close, and the MCP client would see an EOF on
    /// its first read.
    private func createStdioTransport(for provider: MCPProvider) async throws -> any MCP.Transport {
        // A per-agent variant owns its own subprocess, keyed apart from the
        // shared one so tearing down either never stops the other.
        let variantKey = provider.credentialAgentId.map { VariantKey(providerId: provider.id, agentId: $0) }
        switch provider.executionHost {
        case .host:
            let runner = try await MCPStdioHostRunner.make(provider: provider)
            let providerId = provider.id
            await runner.setProcessExitHandler { [weak self] exitCode in
                Task { @MainActor in
                    guard let self else { return }
                    if let variantKey {
                        self.evictVariants { $0 == variantKey }
                        return
                    }
                    let tail = await runner.lastStderrTail()
                    self.handleStdioProcessExit(
                        providerId: providerId,
                        exitCode: exitCode,
                        stderrTail: tail
                    )
                }
            }
            try await runner.start()
            if let variantKey {
                variantHostRunners[variantKey] = runner
            } else {
                hostStdioRunners[provider.id] = runner
            }
            return runner.transport
        case .sandbox:
            #if os(macOS)
                let availability = await SandboxManager.shared.checkAvailability()
                guard availability.isAvailable else {
                    // OS doesn't support the sandbox at all (macOS < 26).
                    // No amount of provisioning will fix this — surface
                    // it as the terminal error.
                    throw MCPStdioTransportError.sandboxUnavailable
                }
                // Auto-provision a stopped container. Users expect "enable
                // this stdio provider" to just work; making them open the
                // Sandbox tab first and click Start is friction we can
                // eliminate. `startContainer()` is a no-op when already
                // running, so the happy path stays free.
                if await SandboxManager.shared.status() != .running {
                    do {
                        try await SandboxManager.shared.startContainer()
                    } catch {
                        throw MCPStdioTransportError.processSpawnFailed(
                            "Could not start the Osaurus sandbox: "
                                + error.localizedDescription
                        )
                    }
                }
                // Scope the MCP subprocess to the calling agent (execution
                // context when connect happens mid-turn, else the active
                // agent) — never the shared "default" namespace. Provision
                // first so the Linux user + bridge token exist; in
                // allowlist egress mode the token is also the subprocess's
                // proxy credential.
                let agentId =
                    provider.credentialAgentId ?? ChatExecutionContext.currentAgentId
                    ?? AgentManager.shared.activeAgent.id
                let agentName = SandboxAgentProvisioner.linuxName(for: agentId.uuidString)
                do {
                    try await SandboxAgentProvisioner.shared.ensureProvisioned(agentId: agentId)
                } catch {
                    throw MCPStdioTransportError.processSpawnFailed(
                        "Could not provision the sandbox agent: " + error.localizedDescription
                    )
                }
                let runner = try SandboxStdioRunner(provider: provider, agentName: agentName)
                let providerId = provider.id
                await runner.setProcessExitHandler { [weak self] exitCode in
                    Task { @MainActor in
                        guard let self else { return }
                        if let variantKey {
                            self.evictVariants { $0 == variantKey }
                            return
                        }
                        let tail = await runner.lastStderrTail()
                        let restarted = await runner.wasStoppedByPodRestart()
                        self.handleStdioProcessExit(
                            providerId: providerId,
                            exitCode: exitCode,
                            stderrTail: tail
                        )
                        if restarted {
                            await self.reconnectAfterSandboxRestart(providerId: providerId, agentName: agentName)
                        }
                    }
                }
                try await runner.start()
                if let variantKey {
                    variantSandboxRunners[variantKey] = runner
                } else {
                    sandboxStdioRunners[provider.id] = runner
                }
                return runner.transport
            #else
                throw MCPStdioTransportError.sandboxUnavailable
            #endif
        }
    }

    /// Build the HTTP transport for a provider, including any cached auth
    /// headers. OAuth refresh-before-connect happens inside this method so
    /// every entrypoint (connect / testConnection) goes through the same gate.
    ///
    /// Headers are injected per-request via the transport's request modifier
    /// instead of `httpAdditionalHeaders` — Apple documents the latter as
    /// unsupported for `Authorization`, and per-request injection also covers
    /// the SDK's SSE reconnects. Timeout semantics live in
    /// `MCPHTTPTransportBuilder`.
    private func createHTTPTransport(for provider: MCPProvider) async throws -> HTTPClientTransport {
        guard let endpoint = URL(string: provider.url) else {
            throw MCPProviderError.invalidURL
        }

        // Build headers. Credential reads can block on a securityd XPC round
        // trip plus decryption — done off the main actor so they can't hang
        // the UI (this method is `@MainActor`).
        let store = CredentialStore.current
        var headers = await Task.detached(priority: .userInitiated) {
            CredentialStore.$taskLocalStore.withValue(store) { provider.resolvedHeaders() }
        }.value
        switch provider.authType {
        case .oauth:
            // The session of the agent this client is for, else the default.
            let session = MCPCredentials.signInSession(provider, agentId: provider.credentialAgentId)
            let tokens = try await ensureFreshOAuthTokens(for: provider, session: session?.keychainSession)
            headers["Authorization"] = "Bearer \(tokens.accessToken)"
        case .bearerToken:
            let token = await Task.detached(priority: .userInitiated) {
                CredentialStore.$taskLocalStore.withValue(store) { provider.resolvedBearerToken() }
            }.value
            if let token, !token.isEmpty {
                headers["Authorization"] = "Bearer \(token)"
            }
        case .none:
            break
        }

        return MCPHTTPTransportBuilder.makeTransport(
            endpoint: endpoint,
            headers: headers,
            streaming: provider.streamingEnabled,
            discoveryTimeout: provider.discoveryTimeout,
            toolCallTimeout: provider.toolCallTimeout
        )
    }

    private enum OAuthTokenPreflightError: LocalizedError {
        case signInRequired
        case missingRefreshToken
        case refreshFailed(underlying: Error, permanent: Bool)

        var errorDescription: String? {
            switch self {
            case .signInRequired:
                return "Sign in required"
            case .missingRefreshToken:
                return "Session expired — please sign in again"
            case .refreshFailed(let underlying, _):
                return "Could not refresh OAuth tokens: \(underlying.localizedDescription)"
            }
        }
    }

    /// Refresh OAuth tokens proactively if they are at-or-near expiry.
    /// `session` is the Keychain session: nil for the primary sign-in.
    private func ensureFreshOAuthTokens(for provider: MCPProvider, session: UUID? = nil) async throws
        -> MCPOAuthTokens
    {
        // Off the main actor: the Keychain read blocks on securityd XPC + decrypt.
        let providerId = provider.id
        let stored = await Task.detached(priority: .userInitiated) {
            MCPProviderKeychain.getOAuthTokens(for: providerId, session: session)
        }.value
        guard let tokens = stored else {
            throw OAuthTokenPreflightError.signInRequired
        }
        guard tokens.isExpired else { return tokens }

        // Skip refresh attempts when we know we have no refresh token to spend.
        guard let rt = tokens.refreshToken, !rt.isEmpty else {
            throw OAuthTokenPreflightError.missingRefreshToken
        }
        do {
            return try await MCPOAuthService.refresh(provider: provider, tokens: tokens, session: session)
        } catch {
            let permanent = MCPOAuthService.isPermanentAuthFailure(error)
            if permanent {
                if let session {
                    // Another session's sign-in ended; the shared client is fine.
                    MCPProviderKeychain.deleteOAuthTokens(for: provider.id, session: session)
                } else {
                    handlePermanentOAuthFailure(providerId: provider.id)
                }
            }
            throw OAuthTokenPreflightError.refreshFailed(underlying: error, permanent: permanent)
        }
    }

    private func handlePermanentOAuthFailure(providerId: UUID) {
        // `SecItemDelete` can block for seconds on securityd / keychain I/O;
        // this method is `@MainActor`, so enqueue the delete on the serial
        // keychain write queue instead of running it synchronously here. The
        // serial queue keeps ordering with any subsequent re-sign-in save.
        Keychain.performInBackground {
            MCPProviderKeychain.deleteOAuthTokens(for: providerId)
        }
        if var state = providerStates[providerId] {
            state.requiresAuth = true
            state.isConnected = false
            state.isConnecting = false
            state.lastError = "Session expired — please sign in again."
            providerStates[providerId] = state
        }
        notifyStatusChanged()
    }

    #if os(macOS)
        /// A pod restart stops every sandboxed stdio server; idle ones are
        /// not running work, so the restart may take them. Bring the
        /// provider back once the new pod is up, but only when its agent
        /// is still a member: reconnecting an evicted agent would itself
        /// force another restart.
        private func reconnectAfterSandboxRestart(providerId: UUID, agentName: String) async {
            let deadline = Date().addingTimeInterval(180)
            while Date() < deadline {
                if await SandboxManager.shared.status() == .running { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard await SandboxManager.shared.status() == .running,
                await SandboxManager.shared.podMemberNames.contains(agentName),
                providerStates[providerId]?.isConnected != true,
                configuration.provider(id: providerId)?.enabled == true
            else { return }
            if var state = providerStates[providerId] {
                state.lastError = nil
                providerStates[providerId] = state
            }
            let name = configuration.provider(id: providerId)?.name ?? providerId.uuidString
            await connectProviderWithTransientRetry(providerId: providerId, providerName: name)
        }
    #endif

    private func handleStdioProcessExit(providerId: UUID, exitCode: Int32, stderrTail: String) {
        guard providerStates[providerId]?.isConnected == true else { return }

        if let tools = registeredTools[providerId] {
            ToolRegistry.shared.unregister(names: tools.map { $0.name })
        }
        if let client = clients.removeValue(forKey: providerId) {
            Task.detached { await client.disconnect() }
        }
        discoveredTools.removeValue(forKey: providerId)
        registeredTools.removeValue(forKey: providerId)
        stopStdioRunners(for: providerId)

        if var state = providerStates[providerId] {
            state.isConnected = false
            state.isConnecting = false
            state.discoveredToolCount = 0
            state.discoveredToolNames = []
            state.discoveredToolSummaries = []
            state.lastStderrTail = stderrTail.isEmpty ? nil : stderrTail
            let codeSuffix = exitCode >= 0 ? " (exit \(exitCode))" : ""
            if stderrTail.isEmpty {
                state.lastError = "Stdio MCP subprocess exited unexpectedly\(codeSuffix)."
            } else {
                state.lastError = "Stdio MCP subprocess exited\(codeSuffix): \(stderrTail)"
            }
            providerStates[providerId] = state
        }
        scheduleToolCatalogChanged()
        notifyStatusChanged()
    }

    private func registerClientNotificationHandlers(client: MCP.Client, providerId: UUID) async {
        await client.onNotification(ToolListChangedNotification.self) { [weak self] _ in
            Task { @MainActor in
                await self?.handleRemoteToolListChanged(providerId: providerId)
            }
        }
        await Self.routeProgressNotifications(from: client)
    }

    nonisolated static func routeProgressNotifications(from client: MCP.Client) async {
        await client.onNotification(ProgressNotification.self) { message in
            MCPProgressRouter.shared.deliver(message.params)
        }
    }

    nonisolated static let clientCapabilities = MCP.Client.Capabilities(
        elicitation: .init(form: .init(), url: .init())
    )

    /// Must run before `connect` so a server can elicit during the first call.
    nonisolated static func installElicitationHandling(on client: MCP.Client, providerName: String) async {
        let clientKey = ObjectIdentifier(client)
        _ = await client.withElicitationHandler { params in
            try await MCPElicitationCoordinator.shared.handle(
                params, clientKey: clientKey, providerName: providerName)
        }
        await client.onNotification(ElicitationCompleteNotification.self) { message in
            MCPElicitationCoordinator.shared.complete(elicitationId: message.params.elicitationId)
        }
    }

    private func handleRemoteToolListChanged(providerId: UUID) async {
        guard let provider = configuration.provider(id: providerId),
            let client = clients[providerId]
        else { return }

        do {
            try await discoverTools(for: providerId, client: client, provider: provider)
        } catch {
            if var state = providerStates[providerId] {
                state.lastError = "Tool list refresh failed: \(error.localizedDescription)"
                providerStates[providerId] = state
            }
            notifyStatusChanged()
        }
    }

    /// Issue a low-cost POST against the server's MCP endpoint to classify an
    /// auth failure, if any. The Swift MCP SDK doesn't expose response status
    /// or headers on its error type, so this is the cheapest correct way to
    /// know whether the connect failed on a 401/403. Returns a result for any
    /// 401/403 — including a bare one with no `WWW-Authenticate` header, which
    /// token-only servers commonly send.
    private nonisolated func probeAuthFailure(for provider: MCPProvider) async -> MCPAuthFailureProbeResult? {
        guard let endpoint = URL(string: provider.url) else { return nil }

        // Use any saved auth so we can distinguish "wrong/expired token" 401 from
        // "no token at all" 401 (the WWW-Authenticate header is the same either way,
        // but sending the existing token avoids tripping rate-limits on the empty path).
        var headers = provider.resolvedHeaders()
        switch provider.authType {
        case .oauth:
            let session = MCPCredentials.signInSession(provider, agentId: provider.credentialAgentId)
            if let tokens = MCPProviderKeychain.getOAuthTokens(for: provider.id, session: session?.keychainSession) {
                headers["Authorization"] = "Bearer \(tokens.accessToken)"
            }
        case .bearerToken:
            if let token = provider.resolvedBearerToken(), !token.isEmpty {
                headers["Authorization"] = "Bearer \(token)"
            }
        case .none:
            break
        }
        return await MCPAuthFailureProbe.probeEndpoint(endpoint: endpoint, headers: headers)
    }

    private func discoverTools(for providerId: UUID, client: MCP.Client, provider: MCPProvider) async throws {
        try await refreshDiscoveredTools(for: providerId, provider: provider) {
            // List tools with timeout, following pagination cursors so servers
            // that split tools/list across pages (e.g. Baserow, #1999) aren't
            // truncated to their first page.
            try await self.withTimeout(seconds: provider.discoveryTimeout) {
                try await client.listAllTools()
            }
        }
    }

    /// Fetch and install a complete provider catalog. Keeping the fetch
    /// outside the replacement operation makes refresh failure atomic from
    /// the registry's perspective and provides a deterministic test seam.
    internal func refreshDiscoveredTools(
        for providerId: UUID,
        provider: MCPProvider,
        fetch: () async throws -> [MCP.Tool]
    ) async throws {
        let mcpTools = try await fetch()
        // Only replace the live catalog after the complete paginated fetch
        // succeeds. A failed tools/list refresh therefore leaves the last
        // executable catalog intact instead of erasing it first.
        replaceDiscoveredTools(mcpTools, for: providerId, provider: provider)
        await publishToolCatalogChanged()
    }

    /// Replace one provider's complete registered catalog. Removing all prior
    /// wrappers first is required even when names are unchanged: schemas are
    /// immutable on `MCPProviderTool`, and a reconnect may return a new JSON
    /// contract or omit tools that existed in the previous session.
    @discardableResult
    internal func replaceDiscoveredTools(
        _ mcpTools: [MCP.Tool],
        for providerId: UUID,
        provider: MCPProvider
    ) -> [MCPProviderTool] {
        if let oldTools = registeredTools[providerId] {
            ToolRegistry.shared.unregister(names: oldTools.map(\.name))
        }

        discoveredTools[providerId] = mcpTools
        let tools = registerDiscoveredTools(mcpTools, for: providerId, provider: provider)
        registeredTools[providerId] = tools

        if var state = providerStates[providerId] {
            state.discoveredToolCount = tools.count
            state.discoveredToolNames = tools.map(\.mcpToolName)
            state.discoveredToolSummaries = tools.map(\.summary)
            providerStates[providerId] = state
        }
        return tools
    }

    /// Wrap each discovered MCP tool and register it with the shared
    /// `ToolRegistry`, returning the wrappers in discovery order.
    ///
    /// `registerMCPTool` auto-enables a tool only on its first registration
    /// and otherwise preserves the saved enabled state, so a per-tool disable
    /// survives re-discovery (launch / autoConnect). Do NOT force-enable here:
    /// that would overwrite the user's choice on every reconnect.
    @discardableResult
    internal func registerDiscoveredTools(
        _ mcpTools: [MCP.Tool],
        for providerId: UUID,
        provider: MCPProvider
    ) -> [MCPProviderTool] {
        var tools: [MCPProviderTool] = []
        var reservedNames = Set(ToolRegistry.shared.registeredToolNames())
        let siblingToolNames = mcpTools.map(\.name)
        for mcpTool in mcpTools {
            let tool = MCPProviderTool(
                mcpTool: mcpTool,
                providerId: providerId,
                providerName: provider.name,
                reservedNames: reservedNames,
                siblingToolNames: siblingToolNames
            )
            tools.append(tool)
            reservedNames.insert(tool.name)
            ToolRegistry.shared.registerMCPTool(tool)
        }
        return tools
    }

    /// Non-rejoining timeout: `valueWithDeadline` abandons an MCP SDK call
    /// that ignores cancellation instead of blocking the caller until it
    /// returns (a `withThrowingTaskGroup` race re-joins the stuck child at
    /// scope exit, so "Connecting…" could still hang forever after the
    /// timeout had nominally fired).
    private func withTimeout<T: Sendable>(seconds: TimeInterval, operation: @escaping @Sendable () async throws -> T)
        async throws -> T
    {
        do {
            return try await valueWithDeadline(seconds: seconds, operationName: "MCP request", operation: operation)
        } catch is DeadlineExceededError {
            throw MCPProviderError.timeout
        }
    }

    private func notifyStatusChanged() {
        NotificationCenter.default.post(name: Foundation.Notification.Name.mcpProviderStatusChanged, object: nil)
    }

    /// Publish catalog changes only after frozen per-session tool snapshots
    /// have been cleared, so notification consumers cannot immediately
    /// recompose against the old names or schemas.
    private func publishToolCatalogChanged() async {
        await SessionToolStateStore.shared.invalidateToolCatalog()
        NotificationCenter.default.post(name: .toolsListChanged, object: nil)
    }

    /// Synchronous lifecycle entry points (disable, disconnect, process exit)
    /// cannot await the session-state actor. Preserve ordering inside the task:
    /// invalidate first, then notify observers.
    private func scheduleToolCatalogChanged() {
        Task { await publishToolCatalogChanged() }
    }
}

// MARK: - Errors

public enum MCPProviderError: LocalizedError {
    case providerNotFound
    case providerDisabled
    case notConnected
    case invalidURL
    case timeout
    case toolExecutionFailed(String)
    case connectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .providerNotFound:
            return "Provider not found"
        case .providerDisabled:
            return "Provider is disabled"
        case .notConnected:
            return "Not connected to provider"
        case .invalidURL:
            return "Invalid server URL"
        case .timeout:
            return "Request timed out"
        case .toolExecutionFailed(let message):
            return "Tool execution failed: \(message)"
        case .connectionFailed(let message):
            return "Connection failed: \(message)"
        }
    }
}
