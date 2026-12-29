//
//  ServerRuntimeSettingsStore.swift
//  osaurus
//
//  Persistence for `VMLXServerRuntimeSettings` — the centralized
//  server/API runtime contract from vmlx-swift. This is the single
//  source of truth for every server-side knob exposed in
//  `ServerView`'s Settings tab.
//
//  Storage layout: `~/.osaurus/config/server-runtime.json`
//
//  Legacy `server.json` (`ServerConfiguration`) keeps owning the NIO
//  socket fields (port, expose, allowedOrigins, eviction, idle
//  residency, body limits, app-shell prefs). On every save here we
//  also project the network/generation fields back into `server.json`
//  so the existing `OsaurusServer` start path keeps working unchanged.
//

import Foundation
import os
@preconcurrency import MLXLMCommon

/// Centralized persistence for `VMLXServerRuntimeSettings`.
public enum ServerRuntimeSettingsStore {
    /// Fingerprint of the previously shipped default, not today's Automatic policy.
    private static let legacyDefaultDiskCachePercent: Double = 10
    /// Emitted after `server-runtime.json` and the hot snapshot have both been
    /// updated successfully. `ServerController` observes this so non-UI
    /// writers (notably `/admin/runtime-settings`) publish the same live value
    /// the runtime consumes.
    static let didSaveNotification = Notification.Name(
        "ai.osaurus.serverRuntimeSettings.didSave"
    )

    /// Serializes disk publication and migration decisions. Cold reads capture
    /// a revision before releasing this lock; a newer save or fixture-directory
    /// change invalidates that read before it can normalize or publish anything.
    /// The hot snapshot still uses its short, independent lock below.
    private static let persistenceLock = NSRecursiveLock()
    private nonisolated(unsafe) static var storageRevision: UInt64 = 0
    private nonisolated(unsafe) static var directoryOverride: URL?

    /// Tests may select a fixture directory. Changing it also invalidates any
    /// in-flight cold read, so an outgoing fixture cannot write into the next.
    public nonisolated static var overrideDirectory: URL? {
        get { persistenceLock.withLock { directoryOverride } }
        set {
            persistenceLock.withLock {
                directoryOverride = newValue
                storageRevision &+= 1
                cachedSnapshot = nil
            }
        }
    }

    /// Hot snapshot accessed by non-MainActor runtime code paths
    /// (`ModelRuntime.buildCacheCoordinatorConfig`, `MLXBatchAdapter`).
    /// Updated on every `save(_:)`.
    ///
    /// Lock-protected: `VMLXServerRuntimeSettings` is a (large) value type, so
    /// an unsynchronized `nonisolated(unsafe)` var let an off-actor reader tear
    /// a struct that a concurrent `save(_:)` was mid-write on. The unfair lock
    /// is only ever held for the pointer-sized optional copy in/out — never
    /// across file IO — so it adds no contention on the hot read path.
    private static let snapshotLock = OSAllocatedUnfairLock<VMLXServerRuntimeSettings?>(
        initialState: nil
    )

    private nonisolated static var cachedSnapshot: VMLXServerRuntimeSettings? {
        get { snapshotLock.withLock { $0 } }
        set { snapshotLock.withLock { $0 = newValue } }
    }

    /// File name. Versioned-ish: the contract version on
    /// `VMLXServerRuntimeSettings.contractVersion` controls the JSON
    /// shape so we don't need a separate filename bump for v1.
    private static let fileName = "server-runtime.json"
    private static let cacheDefaultsMigrationMarkerName =
        ".server-runtime-cache-defaults-v2-migrated"
    private static let pagedCacheDefaultOffMigrationMarkerName =
        ".server-runtime-paged-cache-default-off-v3-migrated"
    private static let memorySafetyOwnedCacheDefaultsMigrationMarkerName =
        ".server-runtime-memory-safety-cache-defaults-v4-migrated"
    private static let liveKVCodecInt8DefaultMigrationMarkerName =
        ".server-runtime-live-kv-codec-int8-default-v5-migrated"
    private static let legacyConcurrencyMigrationMarkerName =
        ".server-runtime-legacy-concurrency-migrated"

    // MARK: - Load / Save

    /// Loads the persisted settings. Returns `nil` when no file exists
    /// and no migration source is present (caller should fall back to
    /// `migratedFromLegacy(...)`).
    public nonisolated static func load() -> VMLXServerRuntimeSettings? {
        readSettings(useCachedSnapshot: false, afterReading: nil)
    }

    /// Per-call read barrier for deterministic concurrent-reader regressions.
    /// No process-global hook or timing-dependent scheduling is required.
    nonisolated static func load(
        afterReading: @escaping @Sendable () -> Void
    ) -> VMLXServerRuntimeSettings? {
        readSettings(useCachedSnapshot: false, afterReading: afterReading)
    }

    private struct DiskRead {
        let url: URL
        let revision: UInt64
        let settings: VMLXServerRuntimeSettings?
    }

    private struct ReadOutcome {
        let settings: VMLXServerRuntimeSettings?
        let didPersist: Bool
    }

    private nonisolated static func captureDiskRead() -> DiskRead {
        let url = fileURL()
        let settings: VMLXServerRuntimeSettings?
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                settings = try JSONDecoder().decode(
                    VMLXServerRuntimeSettings.self,
                    from: Data(contentsOf: url)
                )
            } catch {
                print("[Osaurus] Failed to load ServerRuntimeSettings: \(error)")
                settings = nil
            }
        } else {
            settings = nil
        }
        return DiskRead(url: url, revision: storageRevision, settings: settings)
    }

    private nonisolated static func readSettings(
        useCachedSnapshot: Bool,
        afterReading: (@Sendable () -> Void)?
    ) -> VMLXServerRuntimeSettings? {
        if useCachedSnapshot, afterReading == nil, let cached = cachedSnapshot { return cached }
        let captured = persistenceLock.withLock { captureDiskRead() }
        afterReading?()
        let outcome = persistenceLock.withLock {
            // INVARIANT: a read may never normalize, rewrite, or publish a value
            // captured before a newer save, snapshot override, or directory
            // change. Atomic file replacement alone does not prevent that lost
            // update. Check under the same lock that owns all publications.
            if captured.revision != storageRevision || captured.url != fileURL() {
                if let current = cachedSnapshot {
                    return ReadOutcome(settings: current, didPersist: false)
                }
                return resolveDiskRead(captureDiskRead(), useFallback: useCachedSnapshot)
            }
            return resolveDiskRead(captured, useFallback: useCachedSnapshot)
        }
        postSaveNotification(if: outcome.didPersist)
        return outcome.settings
    }

    /// Called only with persistenceLock held. All migration marker decisions
    /// and the full settings publication belong to this same transaction.
    private nonisolated static func resolveDiskRead(
        _ read: DiskRead,
        useFallback: Bool
    ) -> ReadOutcome {
        if let raw = read.settings {
            let normalized = normalizeLoadedSettings(raw)
            let didPersist =
                normalized != raw
                && persistLocked(normalized, mtpSelectionIsFamilyDefault: false, recordMTPChoice: false)
            if !useFallback { writeLegacyConcurrencyMigrationMarker() }
            if !didPersist {
                cachedSnapshot = normalized
                storageRevision &+= 1
            }
            return ReadOutcome(settings: normalized, didPersist: didPersist)
        }
        guard useFallback else { return ReadOutcome(settings: nil, didPersist: false) }
        let serverConfiguration = diskBackedServerConfiguration() ?? .default
        let fallback =
            legacyConcurrencyMigrationCompleted
            ? resetDefaults(serverConfiguration: serverConfiguration)
            : migratedFromLegacy(serverConfiguration: serverConfiguration, userDefaults: .standard)
        cachedSnapshot = fallback
        storageRevision &+= 1
        return ReadOutcome(settings: fallback, didPersist: false)
    }

    /// Observers may synchronously read settings from another thread. Never
    /// post while holding the disk/publication transaction lock.
    private nonisolated static func postSaveNotification(if didPersist: Bool) {
        if didPersist { NotificationCenter.default.post(name: didSaveNotification, object: nil) }
    }

    /// Loads or builds the settings, performing one-time migration from
    /// `ServerConfiguration` + `UserDefaults` when no file exists. The
    /// returned value is always non-nil. `ServerConfigurationStore` is
    /// `@MainActor`, so this helper must be called from the main actor.
    @MainActor
    public static func loadOrMigrate(
        userDefaults: UserDefaults = .standard
    ) -> VMLXServerRuntimeSettings {
        let outcome = persistenceLock.withLock {
            let loaded = resolveDiskRead(captureDiskRead(), useFallback: false)
            if loaded.settings != nil { return loaded }
            let serverConfiguration = ServerConfigurationStore.load() ?? .default
            let migrated = normalizeLoadedSettings(
                legacyConcurrencyMigrationCompleted
                    ? resetDefaults(serverConfiguration: serverConfiguration)
                    : migratedFromLegacy(serverConfiguration: serverConfiguration, userDefaults: userDefaults)
            )
            let didPersist = persistLocked(
                migrated,
                mtpSelectionIsFamilyDefault: false,
                recordMTPChoice: false
            )
            return ReadOutcome(settings: migrated, didPersist: didPersist)
        }
        postSaveNotification(if: outcome.didPersist)
        return outcome.settings!
    }

    /// Persists the settings to disk and updates the nonisolated
    /// snapshot consumed by `ModelRuntime`.
    public nonisolated static func save(_ settings: VMLXServerRuntimeSettings) {
        persist(settings, mtpSelectionIsFamilyDefault: false)
    }

    /// Internal default selection is not a user override. All ordinary writers
    /// (Settings, admin API, configuration imports) use save(_:).
    nonisolated static func saveFamilyMTPDefault(_ settings: VMLXServerRuntimeSettings) {
        persist(settings, mtpSelectionIsFamilyDefault: true)
    }

    private nonisolated static func persist(
        _ settings: VMLXServerRuntimeSettings,
        mtpSelectionIsFamilyDefault: Bool,
        recordMTPChoice: Bool = true
    ) {
        let didPersist = persistenceLock.withLock {
            persistLocked(
                settings,
                mtpSelectionIsFamilyDefault: mtpSelectionIsFamilyDefault,
                recordMTPChoice: recordMTPChoice
            )
        }
        postSaveNotification(if: didPersist)
    }

    private nonisolated static func persistLocked(
        _ settings: VMLXServerRuntimeSettings,
        mtpSelectionIsFamilyDefault: Bool,
        recordMTPChoice: Bool = true
    ) -> Bool {
        // Do not call snapshot(): its normalization path can itself save.
        let previousMTP =
            cachedSnapshot?.mtp
            ?? (try? Data(contentsOf: fileURL())).flatMap {
                try? JSONDecoder().decode(VMLXServerRuntimeSettings.self, from: $0)
            }?.mtp
            ?? VMLXServerMTPSettings()
        var settings = canonicalizedContextAndKVPolicy(settings)
        settings.mtp = NativeMTPSelectionDefault.adaptiveSelection(settings.mtp)
        // Anything we write is by definition current-schema, so stamp it.
        //
        // Without this a saved value could carry a stale (or absent)
        // `schemaVersion`, and the next `load()` would run the one-time
        // migrations over settings the user had just chosen — re-applying the
        // 10% reset on top of a deliberate share. It also keeps save/load a
        // true round trip, which is what the store's own equality tests assert.
        settings.schemaVersion = VMLXServerRuntimeSettings.contractVersion
        let url = fileURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(settings).write(to: url, options: [.atomic])
            if recordMTPChoice {
                NativeMTPSelectionDefault.recordSavedChoice(
                    // A cold save may read the legacy representation directly
                    // from disk. Compare the same representation on both sides
                    // so an unrelated edit does not become an explicit MTP choice.
                    previous: NativeMTPSelectionDefault.adaptiveSelection(previousMTP),
                    next: settings.mtp,
                    isFamilyDefault: mtpSelectionIsFamilyDefault
                )
            }
            writeLegacyConcurrencyMigrationMarker()
            cachedSnapshot = settings
            storageRevision &+= 1
            return true
        } catch {
            print("[Osaurus] Failed to save ServerRuntimeSettings: \(error)")
            return false
        }
    }

    // MARK: - Nonisolated snapshot

    /// Latest snapshot. Safe to call from any actor context; the value
    /// is updated on every `save(_:)` so the runtime always sees the
    /// last persisted configuration without a MainActor hop.
    public nonisolated static func snapshot() -> VMLXServerRuntimeSettings {
        readSettings(useCachedSnapshot: true, afterReading: nil)!
    }

    nonisolated static func snapshot(
        afterReading: @escaping @Sendable () -> Void
    ) -> VMLXServerRuntimeSettings {
        readSettings(useCachedSnapshot: true, afterReading: afterReading)!
    }

    /// Reset the in-memory snapshot. Tests use this to force the next
    /// call to re-read from disk.
    public nonisolated static func invalidateSnapshot() {
        persistenceLock.withLock {
            cachedSnapshot = nil
            storageRevision &+= 1
        }
    }

    /// Pin the in-memory snapshot for THIS PROCESS ONLY, WITHOUT persisting to
    /// disk. Unlike `save(_:)`, this never writes `server-runtime.json`, so it
    /// cannot mutate the user's saved server settings. The eval CLI uses it to
    /// force a KV-cache regime (e.g. memory-only) for a run so the
    /// self-declared `OSAURUS_EVALS_KV_REGIME` provenance matches the actual
    /// runtime instead of silently inheriting the persisted/default config.
    public nonisolated static func overrideSnapshotInMemory(_ settings: VMLXServerRuntimeSettings) {
        persistenceLock.withLock {
            cachedSnapshot = settings
            storageRevision &+= 1
        }
    }

    /// Whether the user explicitly selected the dangerous profile with no
    /// replacement physical-memory ceiling. This is the shared switch for
    /// Osaurus-owned load refusal/send/eviction gates; keeping it here prevents
    /// the settings UI and runtime from assigning different meanings to the
    /// final slider position.
    public nonisolated static func automaticMemoryLimitsDisabled(
        for settings: VMLXServerRuntimeSettings? = nil
    ) -> Bool {
        let settings = settings ?? snapshot()
        return settings.memorySafety.mode == .diagnosticDangerous
            && settings.memorySafety.customPhysicalMemoryFraction == nil
    }

    public nonisolated static func modelLoadRAMThresholds(
        for settings: VMLXServerRuntimeSettings? = nil
    ) -> (soft: Double, hard: Double) {
        if automaticMemoryLimitsDisabled(for: settings) {
            return (soft: 1.0, hard: 1.0)
        }
        let configuration = diskBackedServerConfiguration() ?? .default
        return ServerConfiguration.normalizedModelLoadRAMThresholds(
            soft: configuration.modelLoadRAMSoftThreshold,
            hard: configuration.modelLoadRAMHardThreshold
        )
    }

    /// The one Osaurus-owned memory-plan resolver used by settings,
    /// diagnostics, cache construction, and model loads. In the explicit No
    /// Automatic Limits mode, blank custom fields remove Osaurus percentage
    /// caps while explicit advanced/cache/concurrency overrides remain in
    /// force. Engine/platform allocation failures can still occur.
    public nonisolated static func resolvedMemorySafetyPlan(
        for settings: VMLXServerRuntimeSettings,
        baseLoadConfiguration: LoadConfiguration = .default,
        bundleFacts: LoadBundleFacts? = nil,
        host: MemoryStatus? = nil,
        request: VMLXMemoryRequestEstimate? = nil,
        sandboxVMBytes: UInt64 = SandboxMemoryReservation.currentBytes
    ) -> VMLXResolvedMemorySafetyPlan {
        let settings = canonicalizedContextAndKVPolicy(settings)
        // The running sandbox VM holds its guest RAM out of the same unified
        // memory, so a request has to fit alongside it. The diagnostic mode
        // promises no automatic caps and is left alone.
        let sandboxShare = settings.memorySafety.mode == .diagnosticDangerous ? 0 : sandboxVMBytes
        var admittedRequest = request
        if sandboxShare > 0, let estimate = request?.workingSetBytes {
            let (sum, overflow) = estimate.addingReportingOverflow(sandboxShare)
            admittedRequest?.workingSetBytes = overflow ? UInt64.max : sum
        }
        var plan = settings.resolvedMemorySafetyPlan(
            baseLoadConfiguration: baseLoadConfiguration,
            bundleFacts: bundleFacts,
            host: host,
            request: admittedRequest
        )
        if settings.memorySafety.mode == .diagnosticDangerous {
            if settings.memorySafety.customPhysicalMemoryFraction == nil {
                plan.loadConfiguration.memoryLimit = .unlimited
                plan.resolvedLoadBudgetBytes = nil
            }
            if settings.memorySafety.customMaxConcurrentSequences == nil,
                settings.concurrency.maxConcurrentSequences == nil
            {
                plan.concurrency.maxConcurrentSequences = nil
            }
            plan.warnings.append(
                "No automatic Osaurus memory caps, load refusals, or percentage-based evictions are applied. Explicit advanced/cache/concurrency overrides remain in force; physical and Metal working-set guidance stays visible, and engine/platform allocations can still fail."
            )
        } else {
            plan.resolvedLoadBudgetBytes = plan.loadConfiguration.memoryLimit.resolve(
                physicalMemory: plan.resolvedPhysicalMemoryBytes
            )
            if sandboxShare > 0, let budget = plan.resolvedLoadBudgetBytes {
                plan.resolvedLoadBudgetBytes = budget > sandboxShare ? budget - sandboxShare : 0
                let gb = Double(sandboxShare) / Double(1 << 30)
                plan.warnings.append(
                    String(
                        format:
                            "The running sandbox VM holds ~%.1f GB, so it is taken out of the model load budget. Lower Sandbox → Memory or stop the sandbox to give models more room.",
                        gb))
            }
        }
        plan.displaySummary = memorySafetyDisplaySummary(settings: settings, plan: plan)
        return plan
    }

    /// Effective resident `BatchEngine` capacity. This deliberately resolves
    /// through the same Memory Safety plan displayed by Server Settings, so
    /// profile defaults and explicit overrides cannot disagree with the
    /// engine allocation:
    ///
    /// Memory Safety custom override → Server concurrency override → profile.
    ///
    /// Continuous Batching off always pins the engine to one slot. A profile
    /// with no automatic concurrency cap (the dangerous diagnostic mode)
    /// likewise uses the compile-friendly one-slot floor until the user sets
    /// an explicit value.
    public nonisolated static func resolvedBatchEngineMaxBatchSize(
        for settings: VMLXServerRuntimeSettings? = nil
    ) -> Int {
        let settings = settings ?? snapshot()
        guard settings.concurrency.continuousBatching else { return 1 }
        let resolved =
            resolvedMemorySafetyPlan(for: settings)
            .concurrency.maxConcurrentSequences
            ?? 1
        return min(max(resolved, 1), 32)
    }

    /// Canonicalize Osaurus-owned runtime policy.
    ///
    /// Older builds exposed the same effective cap in two places:
    /// `cache.defaultMaxKVSize` and
    /// `memorySafety.customDefaultMaxKVSize`. vMLX gave the latter
    /// precedence, so two independently editable values could disagree while
    /// the UI showed only one resolved number. Cache settings now own the
    /// explicit override. Preserve the old effective behavior by moving the
    /// higher-precedence legacy value into the cache field, then clearing the
    /// legacy field.
    public nonisolated static func canonicalizedContextAndKVPolicy(
        _ settings: VMLXServerRuntimeSettings
    ) -> VMLXServerRuntimeSettings {
        var canonical = settings
        // Osaurus does not currently expose or execute a SMELT path. Persist
        // an explicit disabled value rather than the vMLX contract's
        // forward-compatible engine-selected default, so a future engine pin
        // cannot silently activate it behind the absent UI.
        canonical.concurrency.smeltMode = .disabled
        if let legacyCap = settings.memorySafety.customDefaultMaxKVSize {
            canonical.cache.defaultMaxKVSize = legacyCap
            canonical.memorySafety.customDefaultMaxKVSize = nil
        }
        return canonical
    }

    /// The saved settings' effective KV-retention cap after Memory Safety
    /// profile resolution. This is the exact cap used to build a newly loaded
    /// model's `CacheCoordinator`; callers must not inspect the raw cache
    /// override and invent their own fallback.
    public nonisolated static func resolvedKVRetentionCap(
        for settings: VMLXServerRuntimeSettings? = nil,
        host: MemoryStatus? = nil
    ) -> Int? {
        resolvedMemorySafetyPlan(
            for: settings ?? snapshot(),
            host: host
        ).cache.defaultMaxKVSize
    }

    private nonisolated static func memorySafetyDisplaySummary(
        settings: VMLXServerRuntimeSettings,
        plan: VMLXResolvedMemorySafetyPlan
    ) -> String {
        let concurrency = plan.concurrency.maxConcurrentSequences.map(String.init) ?? "default"
        let kv = plan.cache.defaultMaxKVSize.map(String.init) ?? "unlimited"
        // This is a configured load plan, not a sample of the process-wide
        // inference allocator. Its actual limit is memory_status.cache_limit.
        let inferenceAllocator = settings.memorySafety.customAllocatorCacheBytes.map {
            "custom_max:\($0)"
        } ?? "runtime_managed"
        return
            "mode=\(settings.memorySafety.mode.rawValue) keep_model_in_memory=\(settings.memorySafety.keepModelInMemory) slider=\(settings.memorySafety.slider) load_cap=\(residentCapSummary(plan.loadConfiguration.memoryLimit)) load_allocator_cap=\(residentCapSummary(plan.loadConfiguration.maxResidentBytes)) inference_allocator=\(inferenceAllocator) max_concurrent=\(concurrency) kv_cap=\(kv)"
    }

    private nonisolated static func residentCapSummary(_ cap: ResidentCap) -> String {
        switch cap {
        case .unlimited:
            return "unlimited"
        case .fraction(let fraction):
            return String(format: "%.2f", fraction)
        case .absolute(let bytes):
            return String(bytes)
        }
    }

    private nonisolated static func normalizeLoadedSettings(
        _ settings: VMLXServerRuntimeSettings
    ) -> VMLXServerRuntimeSettings {
        var normalized = canonicalizedContextAndKVPolicy(settings)
        // Run and persist engine schema migrations. Current migrations preserve
        // explicit percentages and legacy GB; only an unset size is Automatic.
        normalized.migrateToCurrentSchema()
        // Family defaults apply only to unset choices. Never replace a stored Off.
        // Retire only defaults whose provenance was recorded by the old family
        // selector, including API-only launches with no chat view present.
        normalized.mtp = NativeMTPSelectionDefault.adaptiveSelection(
            NativeMTPSelectionDefault.retiringOwnedDefault(normalized.mtp))
        // Osaurus product default for block-diffusion models: 16 denoising
        // steps (~74 tok/s on diffusiongemma-26B-A4B MXFP4, coherent) vs the
        // bundle's 48 (~37 tok/s). Seeded exactly once; afterwards a blank
        // field is an explicit "use bundle default" choice.
        if normalized.generation.diffusionMaxDenoisingSteps == nil,
            !FileManager.default.fileExists(
                atPath: diffusionDefaultsMigrationMarkerURL().path
            )
        {
            normalized.generation.diffusionMaxDenoisingSteps = 16
            writeDiffusionDefaultsMigrationMarker()
        }
        // Osaurus product default: quantize the unquantized Gemma 4 QAT tied
        // head to q6 (GGUF Q6_K-parity head bandwidth) instead of fp16
        // passthrough. This is the safe speed lever — affine head quantization,
        // no compile/model-switch risk — and is the largest out-of-box Gemma 4
        // QAT speedup. Seeded once for installs that have never picked a codec
        // (nil performance, or the engine fp16 default); the marker keeps a
        // user's later explicit fp16 choice sticky.
        if (normalized.performance == nil
            || normalized.performance?.tiedHeadCodec == .fp16Passthrough),
            !FileManager.default.fileExists(
                atPath: tiedHeadDefaultsMigrationMarkerURL().path
            )
        {
            var perf = normalized.effectivePerformance
            perf.tiedHeadCodec = .q6
            normalized.performance = perf
            writeTiedHeadDefaultsMigrationMarker()
        }
        if shouldRepairLegacyCacheDefaults(normalized.cache) {
            // Keep companion-cache repair independent from the live KV codec.
            // Engine-selected is the default policy and resolves to native
            // KV. TurboQuant remains available only through an explicit
            // user-selected codec with explicit bit widths.
            normalized.cache.enableSSMReDerive = true
            writeCacheDefaultsMigrationMarker()
        }
        if shouldRepairPagedCacheDefault(normalized.cache) {
            normalized.cache.pagedKV.enabled = false
            writePagedCacheDefaultOffMigrationMarker()
        }
        if shouldRepairMemorySafetyOwnedCacheDefaults(normalized.cache) {
            normalized.cache.prefix.memoryPercent = nil
            writeMemorySafetyOwnedCacheDefaultsMigrationMarker()
        }
        if shouldMigrateLegacyLiveKVCodecToEngineSelected(normalized.cache) {
            normalized.cache.liveKVCodec = .engineSelected
            writeLiveKVCodecInt8DefaultMigrationMarker()
        }
        warnIfDiskCapIsIgnored(normalized.cache)
        return normalized
    }

    /// Say so when a configured `maxSizeGB` will not be enforced.
    ///
    /// `resolveDiskCacheMaxGB` consults `maxSizePercent` first and only falls
    /// through to `maxSizeGB` when the percent is nil or zero — and the app
    /// writes a percent by default. So a GB cap typed into the config is
    /// accepted, persisted, and then ignored. Measured live: a config asking
    /// for 0.5 GB let the cache grow to 3897 MB, because the percent still
    /// resolved to ~10% of a 3.7 TB volume.
    ///
    /// This does not change which field wins — that is a product decision, and
    /// silently flipping precedence could shrink a cache someone is relying on.
    /// It only refuses to keep the outcome secret, which is a trap under either
    /// precedence.
    private static let ignoredDiskCapWarningLock = OSAllocatedUnfairLock<Set<String>>(
        initialState: []
    )

    private nonisolated static func warnIfDiskCapIsIgnored(
        _ cache: VMLXServerCacheSettings
    ) {
        guard let gb = cache.blockDisk.maxSizeGB, gb > 0,
            let percent = cache.blockDisk.maxSizePercent, percent > 0
        else { return }
        // Once per distinct pair per process. Normalization runs on more than
        // one load path, so an ungated notice printed twice on every launch —
        // and a warning a user learns to scroll past has stopped warning.
        let seen = ignoredDiskCapWarningLock.withLock { state -> Bool in
            let key = "\(gb)|\(percent)"
            defer { state.insert(key) }
            return state.contains(key)
        }
        if seen { return }
        NSLog(
            "[Settings] cache.blockDisk.maxSizeGB=%@ is NOT in effect: "
                + "maxSizePercent=%@ takes precedence and is what the disk cache "
                + "will enforce. Clear maxSizePercent to use the GB value.",
            String(format: "%g", gb),
            String(format: "%g", percent)
        )
    }

    private nonisolated static func shouldRepairLegacyCacheDefaults(
        _ cache: VMLXServerCacheSettings
    ) -> Bool {
        guard !FileManager.default.fileExists(atPath: cacheDefaultsMigrationMarkerURL().path) else {
            return false
        }
        return cache.prefix.enabled
            && cache.prefix.legacyEntryCountCache == false
            && cache.prefix.memoryLimitMB == nil
            && cache.prefix.memoryPercent == 15.0
            && cache.prefix.ttlMinutes == nil
            && cache.pagedKV.enabled
            && cache.pagedKV.blockSize == nil
            && cache.pagedKV.maxBlocks == nil
            && cache.liveKVCodec == .none
            && cache.turboQuantKeyBits == nil
            && cache.turboQuantValueBits == nil
            && cache.defaultMaxKVSize == 65536
            && cache.longPromptMultiplier == 2.0
            && cache.storedKVCodec == .auto
            && cache.legacyDisk.enabled == false
            && cache.legacyDisk.maxSizeGB == nil
            && cache.blockDisk.enabled
            && cache.blockDisk.maxSizeGB == nil
            // Recognize the historical shipped profile without treating an
            // arbitrary explicit percentage as an untouched cache default.
            && (cache.blockDisk.maxSizePercent == nil
                || cache.blockDisk.maxSizePercent
                    == legacyDefaultDiskCachePercent)
            && cache.blockDisk.directory == nil
            && cache.enableSSMReDerive == false
    }

    private nonisolated static func writeCacheDefaultsMigrationMarker() {
        let url = cacheDefaultsMigrationMarkerURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? Data().write(to: url, options: [.atomic])
    }

    private nonisolated static func shouldRepairPagedCacheDefault(
        _ cache: VMLXServerCacheSettings
    ) -> Bool {
        guard !FileManager.default.fileExists(atPath: pagedCacheDefaultOffMigrationMarkerURL().path) else {
            return false
        }
        return cache.prefix.enabled
            && cache.prefix.legacyEntryCountCache == false
            && cache.prefix.memoryLimitMB == nil
            && cache.prefix.memoryPercent == 15.0
            && cache.prefix.ttlMinutes == nil
            && cache.pagedKV.enabled
            && cache.pagedKV.blockSize == nil
            && cache.pagedKV.maxBlocks == nil
            && (cache.liveKVCodec == .engineSelected || cache.liveKVCodec == .none)
            && cache.turboQuantKeyBits == nil
            && cache.turboQuantValueBits == nil
            && cache.defaultMaxKVSize == 65536
            && cache.longPromptMultiplier == 2.0
            && cache.storedKVCodec == .auto
            && cache.legacyDisk.enabled == false
            && cache.legacyDisk.maxSizeGB == nil
            && cache.blockDisk.enabled
            && cache.blockDisk.maxSizeGB == nil
            // Recognize the historical shipped profile without treating an
            // arbitrary explicit percentage as an untouched cache default.
            && (cache.blockDisk.maxSizePercent == nil
                || cache.blockDisk.maxSizePercent
                    == legacyDefaultDiskCachePercent)
            && cache.blockDisk.directory == nil
            && cache.enableSSMReDerive
    }

    private nonisolated static func writePagedCacheDefaultOffMigrationMarker() {
        let url = pagedCacheDefaultOffMigrationMarkerURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? Data().write(to: url, options: [.atomic])
    }

    private nonisolated static func shouldRepairMemorySafetyOwnedCacheDefaults(
        _ cache: VMLXServerCacheSettings
    ) -> Bool {
        guard
            !FileManager.default.fileExists(
                atPath: memorySafetyOwnedCacheDefaultsMigrationMarkerURL().path
            )
        else { return false }
        return cache.prefix.enabled
            && cache.prefix.legacyEntryCountCache == false
            && cache.prefix.memoryLimitMB == nil
            && cache.prefix.memoryPercent == 15.0
            && cache.prefix.ttlMinutes == nil
            && cache.pagedKV.enabled == false
            && (cache.liveKVCodec == .engineSelected || cache.liveKVCodec == .none)
            && cache.turboQuantKeyBits == nil
            && cache.turboQuantValueBits == nil
            && (cache.defaultMaxKVSize == nil || cache.defaultMaxKVSize == 65536)
            && cache.longPromptMultiplier == 2.0
            && cache.legacyDisk.enabled == false
            && cache.blockDisk.enabled
            && cache.enableSSMReDerive
    }

    private nonisolated static func writeMemorySafetyOwnedCacheDefaultsMigrationMarker() {
        let url = memorySafetyOwnedCacheDefaultsMigrationMarkerURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? Data().write(to: url, options: [.atomic])
    }

    /// Upgrade historical untouched `liveKVCodec == .none` persisted configs to `.engineSelected`
    /// (INT8 `affine(8,64)` default on both M5 and non-M5 Macs) while preserving explicit `.native`
    /// FP16 selections.
    private nonisolated static func shouldMigrateLegacyLiveKVCodecToEngineSelected(
        _ cache: VMLXServerCacheSettings
    ) -> Bool {
        guard !FileManager.default.fileExists(
            atPath: liveKVCodecInt8DefaultMigrationMarkerURL().path
        ) else { return false }
        return cache.liveKVCodec == .none
    }

    private nonisolated static func writeLiveKVCodecInt8DefaultMigrationMarker() {
        let url = liveKVCodecInt8DefaultMigrationMarkerURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? Data().write(to: url, options: [.atomic])
    }

    // MARK: - Migration

    /// Builds a settings value from the legacy `ServerConfiguration`
    /// fields + `UserDefaults`. Fields with no legacy counterpart
    /// inherit the vmlx defaults.
    public nonisolated static func migratedFromLegacy(
        serverConfiguration: ServerConfiguration,
        userDefaults: UserDefaults
    ) -> VMLXServerRuntimeSettings {
        let rawMaxBatch = userDefaults.integer(
            forKey: "ai.osaurus.scheduler.mlxBatchEngineMaxBatchSize"
        )
        return initialSettings(
            serverConfiguration: serverConfiguration,
            legacyMaxBatchSize: rawMaxBatch > 0 ? min(rawMaxBatch, 32) : nil
        )
    }

    /// Product defaults for an explicit Settings-panel reset. Unlike the
    /// one-time missing-file migration, reset never consults the retired
    /// BatchEngine `UserDefaults` key and therefore cannot resurrect an old
    /// pre-`server-runtime.json` override.
    public nonisolated static func resetDefaults(
        serverConfiguration: ServerConfiguration = .default
    ) -> VMLXServerRuntimeSettings {
        initialSettings(
            serverConfiguration: serverConfiguration,
            legacyMaxBatchSize: nil
        )
    }

    private nonisolated static func initialSettings(
        serverConfiguration: ServerConfiguration,
        legacyMaxBatchSize: Int?
    ) -> VMLXServerRuntimeSettings {
        var settings = VMLXServerRuntimeSettings()

        // Network: project port + exposeToNetwork + CORS into vmlx
        // network settings.
        settings.network = VMLXServerNetworkSettings(
            host: serverConfiguration.exposeToNetwork ? "0.0.0.0" : "127.0.0.1",
            port: serverConfiguration.port,
            apiKey: nil,
            servedModelName: nil,
            rateLimitRequestsPerMinute: nil,
            timeoutSeconds: nil,
            logLevel: .info,
            corsOrigins: serverConfiguration.allowedOrigins.isEmpty
                ? ["*"]
                : serverConfiguration.allowedOrigins
        )

        // Generation defaults: only `genTopP` had a legacy override
        // surfaced in the UI. Everything else stays nil so model
        // defaults still win.
        let defaultTopP = ServerConfiguration.default.genTopP
        settings.generation = VMLXServerGenerationDefaults(
            streamInterval: 1,
            maxTokens: nil,
            temperature: nil,
            topP: serverConfiguration.genTopP == defaultTopP
                ? nil
                : Double(serverConfiguration.genTopP),
            topK: nil,
            minP: nil,
            repetitionPenalty: nil
        )
        settings.generation.diffusionMaxDenoisingSteps = 16
        writeDiffusionDefaultsMigrationMarker()

        // Concurrency: the legacy UserDefaults key is supplied only by the
        // first-run migration above. All normal runtime reads and explicit
        // resets use `server-runtime.json` plus Memory Safety profile
        // resolution.
        settings.concurrency = VMLXServerConcurrencySettings(
            maxConcurrentSequences: legacyMaxBatchSize,
            prefillBatchSize: nil,
            prefillStepSize: nil,
            completionBatchSize: nil,
            continuousBatching: true,
            smeltMode: .disabled
        )

        // Cache: seed the engine-owned topology with automatic policy.
        // Prefix, block-disk L2, and SSM rederive are on by default; paged
        // RAM KV is opt-in because it only helps materially for multibatch
        // workloads. Engine-selected live KV stays native/fp16 for every
        // family. TurboQuant remains an explicit user opt-in with bit widths.
        settings.cache = VMLXServerCacheSettings(
            prefix: VMLXPrefixCacheSettings(
                enabled: true,
                legacyEntryCountCache: false,
                memoryLimitMB: nil,
                memoryPercent: nil,
                ttlMinutes: nil
            ),
            pagedKV: VMLXPagedKVCacheSettings(
                enabled: false,
                blockSize: nil,
                maxBlocks: nil
            ),
            liveKVCodec: .engineSelected,
            turboQuantKeyBits: nil,
            turboQuantValueBits: nil,
            // nil so the RAM-safety slider governs the default KV/context cap:
            // vmlx resolves `customDefaultMaxKVSize ?? cache.defaultMaxKVSize
            // ?? profile.defaultMaxKVSize`, so a non-nil seed here would pin the
            // cap and make the slider inert. The default slider position
            // (safe_auto) resolves to 65536, so the out-of-box cap is unchanged;
            // moving the slider (strict -> 16384, performance -> 131072,
            // diagnostic -> uncapped) now actually takes effect. Users can still
            // set an explicit cap in Cache settings, which overrides the slider.
            defaultMaxKVSize: nil,
            longPromptMultiplier: 2.0,
            storedKVCodec: .auto,
            legacyDisk: VMLXDiskCacheSettings(
                enabled: false,
                maxSizeGB: nil,
                directory: nil
            ),
            blockDisk: VMLXBlockDiskCacheSettings(
                enabled: true,
                maxSizeGB: nil,
                directory: nil
            ),
            enableSSMReDerive: true
        )
        // A fresh install already uses the profile-owned nil default. Mark the
        // migration complete now so a later user-selected 15% cap is not
        // mistaken for the historical implicit 15% default.
        writeMemorySafetyOwnedCacheDefaultsMigrationMarker()

        // Multimodal: keep media-salt requirement on (paired with any
        // reuse tier) and default to vmlx auto behavior.
        settings.multimodal = VMLXServerMultimodalSettings(
            vlmMode: .auto,
            requireMediaSaltForCache: true,
            enableVideo: true,
            enableAudio: true
        )

        // MTP / Power / Tools: vmlx defaults are good starting values.
        settings.mtp = VMLXServerMTPSettings()
        settings.power = VMLXServerPowerSettings()
        settings.tools = VMLXServerToolSettings()

        return settings
    }

    /// Project the vmlx runtime settings back into the legacy
    /// `ServerConfiguration` JSON so the NIO socket + CORS middleware
    /// keep reading from the same source after the new UI saves.
    public nonisolated static func projectIntoLegacy(
        _ settings: VMLXServerRuntimeSettings,
        base: ServerConfiguration
    ) -> ServerConfiguration {
        var updated = base
        if let port = settings.network.port {
            updated.port = port
        }
        updated.exposeToNetwork = settings.network.host == "0.0.0.0"
        // CORS: drop the wildcard sentinel ("*") when projecting back
        // since legacy code uses an empty array to mean "no extra
        // origins". The new UI keeps "*" as an explicit allow-all.
        let projectedOrigins = settings.network.corsOrigins
            .filter { $0 != "*" }
        updated.allowedOrigins = projectedOrigins
        updated.genTopP =
            settings.generation.topP.map(Float.init)
            ?? ServerConfiguration.default.genTopP
        return updated
    }

    // MARK: - Paths

    private nonisolated static func directoryURL() -> URL {
        if let override = overrideDirectory { return override }
        return OsaurusPaths.config()
    }

    private nonisolated static func fileURL() -> URL {
        directoryURL().appendingPathComponent(fileName)
    }

    private nonisolated static func cacheDefaultsMigrationMarkerURL() -> URL {
        directoryURL().appendingPathComponent(cacheDefaultsMigrationMarkerName)
    }

    /// One-shot seed of the Osaurus diffusion default (16 denoising steps,
    /// the measured speed/quality knee for diffusiongemma-26B-A4B). The
    /// marker keeps a user's later "blank = bundle default" choice sticky.
    static let diffusionDefaultsMigrationMarkerName =
        "diffusion-defaults-migrated.marker"

    private nonisolated static func diffusionDefaultsMigrationMarkerURL() -> URL {
        directoryURL().appendingPathComponent(diffusionDefaultsMigrationMarkerName)
    }

    private nonisolated static func writeDiffusionDefaultsMigrationMarker() {
        let url = diffusionDefaultsMigrationMarkerURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? Data().write(to: url, options: [.atomic])
    }

    /// Osaurus product default for the tied-LM-head codec: q6 (6-bit affine,
    /// the bandwidth/quality point matching the llama.cpp Q6_K output head used
    /// by the documented GGUF baselines). Gemma 4 QAT bundles ship the 262k
    /// tied head UNQUANTIZED (fp16), which streams ~1 GB/token; q6 is the safe
    /// speed lever (no model-switch-compile risk, unlike compiled decode).
    /// Seeded once; afterwards the user's explicit codec choice (including
    /// fp16 passthrough) stays sticky.
    static let tiedHeadDefaultsMigrationMarkerName =
        "tied-head-q6-default-migrated.marker"

    private nonisolated static func tiedHeadDefaultsMigrationMarkerURL() -> URL {
        directoryURL().appendingPathComponent(tiedHeadDefaultsMigrationMarkerName)
    }

    private nonisolated static func writeTiedHeadDefaultsMigrationMarker() {
        let url = tiedHeadDefaultsMigrationMarkerURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? Data().write(to: url, options: [.atomic])
    }

    private nonisolated static func pagedCacheDefaultOffMigrationMarkerURL() -> URL {
        directoryURL().appendingPathComponent(pagedCacheDefaultOffMigrationMarkerName)
    }

    private nonisolated static func memorySafetyOwnedCacheDefaultsMigrationMarkerURL() -> URL {
        directoryURL().appendingPathComponent(memorySafetyOwnedCacheDefaultsMigrationMarkerName)
    }

    private nonisolated static func liveKVCodecInt8DefaultMigrationMarkerURL() -> URL {
        directoryURL().appendingPathComponent(liveKVCodecInt8DefaultMigrationMarkerName)
    }

    private nonisolated static var legacyConcurrencyMigrationCompleted: Bool {
        FileManager.default.fileExists(atPath: legacyConcurrencyMigrationMarkerURL().path)
    }

    private nonisolated static func legacyConcurrencyMigrationMarkerURL() -> URL {
        directoryURL().appendingPathComponent(legacyConcurrencyMigrationMarkerName)
    }

    private nonisolated static func writeLegacyConcurrencyMigrationMarker() {
        // Called from every `load()` and `save(_:)`, both of which can run
        // on the main thread. The marker is write-once by design, so skip
        // the disk touch when it already exists — re-writing an empty file
        // on every settings save stalled the main thread on contended disks
        // (production hang APPLE-MACOS-1B7).
        guard !legacyConcurrencyMigrationCompleted else { return }
        let url = legacyConcurrencyMigrationMarkerURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? Data().write(to: url, options: [.atomic])
    }

    private nonisolated static func legacyConfigurationFileURL() -> URL {
        if let override = overrideDirectory {
            return override.appendingPathComponent("server.json")
        }
        return OsaurusPaths.resolvePath(new: OsaurusPaths.serverConfigFile(), legacy: "ServerConfiguration.json")
    }

    private nonisolated static func diskBackedServerConfiguration() -> ServerConfiguration? {
        let url = legacyConfigurationFileURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? JSONDecoder().decode(ServerConfiguration.self, from: Data(contentsOf: url))
    }
}
