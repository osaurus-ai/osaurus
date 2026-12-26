//
//  EvalBootstrap.swift
//  OsaurusEvalsKit
//
//  Startup bootstrapping for the out-of-process eval CLI.
//

import CryptoKit
import Darwin
import Foundation
@preconcurrency import MLXLMCommon
import OsaurusCore

/// Path of this process's isolated root, published for the `atexit` hook.
/// A C `atexit` handler cannot capture context, so the path lives in a
/// file-scope global; single assignment before registration, read once at
/// exit — no concurrent mutation in practice.
nonisolated(unsafe) private var isolatedRootCleanupPath: String?

/// Caller preference for loading installed native plugins before an eval run.
/// This is separate from index bootstrapping because index-only suites should
/// not pay the `dlopen` cost or inherit a bad local plugin's startup hang.
public enum EvalInstalledPluginBootstrapPreference: Sendable, Equatable {
    case automatic
    case force
    case disabled
}

/// Search-index lanes needed by the selected capability-search cases.
/// Keeping this scoped avoids making a method-only eval wait on tool
/// registry sync or SKILL.md rebuilds that cannot affect its verdict.
public struct EvalSearchIndexBootstrapScope: Sendable, Equatable {
    public let tools: Bool
    public let methods: Bool
    public let skills: Bool

    public init(tools: Bool = false, methods: Bool = false, skills: Bool = false) {
        self.tools = tools
        self.methods = methods
        self.skills = skills
    }

    public var isEmpty: Bool {
        !tools && !methods && !skills
    }

    public static let empty = EvalSearchIndexBootstrapScope()
}

/// Minimal bootstrap work needed before the first eval case can run.
/// The CLI uses this to bound expensive host-app setup without making pure
/// data suites depend on local plugin state.
public struct EvalBootstrapPlan: Sendable, Equatable {
    public let loadInstalledPlugins: Bool
    public let searchIndexScope: EvalSearchIndexBootstrapScope

    public init(
        loadInstalledPlugins: Bool,
        searchIndexScope: EvalSearchIndexBootstrapScope
    ) {
        self.loadInstalledPlugins = loadInstalledPlugins
        self.searchIndexScope = searchIndexScope
    }

    public init(loadInstalledPlugins: Bool, initializeSearchIndices: Bool) {
        self.init(
            loadInstalledPlugins: loadInstalledPlugins,
            searchIndexScope: initializeSearchIndices
                ? EvalSearchIndexBootstrapScope(tools: true, methods: true, skills: true)
                : .empty
        )
    }

    public var initializeSearchIndices: Bool {
        !searchIndexScope.isEmpty
    }

    public var requiresWork: Bool {
        loadInstalledPlugins || !searchIndexScope.isEmpty
    }

    /// Union of several per-suite plans — the bootstrap for a multi-suite
    /// (`--suite A --suite B`) run, where ONE process must satisfy every
    /// selected suite: plugins load if ANY suite needs them, and each index
    /// lane comes up if ANY suite touches it. Over-provisioning a lane for
    /// a sibling suite is harmless; under-provisioning skips cases.
    public static func merged(_ plans: [EvalBootstrapPlan]) -> EvalBootstrapPlan {
        EvalBootstrapPlan(
            loadInstalledPlugins: plans.contains { $0.loadInstalledPlugins },
            searchIndexScope: EvalSearchIndexBootstrapScope(
                tools: plans.contains { $0.searchIndexScope.tools },
                methods: plans.contains { $0.searchIndexScope.methods },
                skills: plans.contains { $0.searchIndexScope.skills }
            )
        )
    }

    public static func make(
        suite: EvalSuite,
        filter: String?,
        preference: EvalInstalledPluginBootstrapPreference
    ) -> EvalBootstrapPlan {
        switch preference {
        case .force:
            return EvalBootstrapPlan(loadInstalledPlugins: true, searchIndexScope: .empty)
        case .automatic:
            // Auto-load installed native plugins when a selected case
            // explicitly requires one (`fixtures.requirePlugins`, e.g. the
            // capability_claims browser cases). Without this those cases skip
            // as "missing plugins" even when the plugin is installed on disk.
            // Plugin bootstrap (`EvalHostBootstrap.loadInstalledPlugins`) also
            // brings up the search indices, so no extra index scope is needed.
            // Suites with no plugin-required selected case keep avoiding the
            // dlopen cost and only bring up the index lanes they need.
            // `--bootstrap-plugins` (`.force`) still forces loading;
            // `--no-bootstrap-plugins` (`.disabled`) opts out even when cases
            // request plugins.
            if suite.selectedCasesRequireInstalledPlugins(filter: filter) {
                return EvalBootstrapPlan(loadInstalledPlugins: true, searchIndexScope: .empty)
            }
            return EvalBootstrapPlan(
                loadInstalledPlugins: false,
                searchIndexScope: suite.searchIndexBootstrapScopeWithoutPluginBootstrap(filter: filter)
            )
        case .disabled:
            return EvalBootstrapPlan(
                loadInstalledPlugins: false,
                searchIndexScope: suite.searchIndexBootstrapScopeWithoutPluginBootstrap(filter: filter)
            )
        }
    }
}

/// Runs the selected bootstrap plan. Full plugin bootstrap delegates to
/// `EvalHostBootstrap` so the eval CLI mirrors the host app when a run
/// forces plugin loading; index-only bootstrap deliberately avoids native
/// plugin loading.
@MainActor
public enum EvalBootstrap {
    /// Isolate ALL persistent Osaurus storage for this eval process,
    /// unconditionally.
    ///
    /// Every eval run — pure data suites included — gets a throwaway
    /// `osaurus-evals-<uuid>` root under `$TMPDIR`, so nothing an eval case
    /// seeds or a model executes (fixture agents, schedules, providers,
    /// memory rows, methods, skills, chat history, KV caches) can ever land
    /// in the user's real `~/.osaurus` contexts. This replaces the old
    /// conditional search-/config-isolation pair: partial isolation left
    /// ad-hoc runs (memory, agent_loop, capability_claims without a
    /// default_agent case) writing eval fixtures into the live root.
    ///
    /// The isolated root is seeded with the few host resources evals must
    /// still see (see `seedHostSnapshots`):
    ///   - `Tools/` symlink (installed native plugins, read-only dylib scan)
    ///     when the plan loads plugins;
    ///   - `cache/external-models.json` symlink so HF-cache / LM-Studio MLX
    ///     models stay resolvable (the manifest records absolute paths);
    ///   - a COPY of `config/chat.json` so `--model auto` resolves against
    ///     the user's configured default model without exposing the real
    ///     file to writes;
    ///   - a COPY of `config/sandbox.json` so sandbox suites still detect a
    ///     provisioned host (`setupComplete`) — provisioning stamps written
    ///     during the run land in the throwaway copy;
    ///   - a COPY of `config/prefill-tuning.json` so hermetic runs apply the
    ///     same measured prefill step sizes the production runtime uses;
    ///   - a snapshot of `config/server-runtime.json` so loading, memory,
    ///     generation, and cache policy match the app; both writable KV
    ///     directories are redirected into the isolated root;
    ///   - a `container/` symlink: the sandbox VM (kernel, rootfs, workspace)
    ///     is host-global BY DESIGN — boot costs minutes and the container is
    ///     shared with the host app — so it is the one deliberate exception
    ///     to isolation. Per-case sandbox-agent cleanup still runs;
    ///   - a `models/` mirror of the real models directory (per-model
    ///     symlinks, see `seedIsolatedModelsDirectory`), wired through
    ///     `DirectoryPickerService.setProcessModelsDirectoryOverride` so a
    ///     models prune/delete can never destroy real weights and downloads
    ///     die with the root. Skipped when the caller set `OSU_MODELS_DIR`.
    ///
    /// Returns the temp root, or nil when the root is ALREADY overridden
    /// (e.g. a test set `OsaurusPaths.overrideRoot`) — the first isolation
    /// owns the seeds; a second caller must not clobber them.
    ///
    /// Lifecycle: the root is a THROWAWAY, and each one can grow to ~10 GB
    /// (the KV regime override points `cache/kv_v2` inside it). Left behind,
    /// they accumulate until the disk itself degrades decode speed — a
    /// 20260702 optimization-loop marathon leaked 11 roots / ~100 GB into
    /// `$TMPDIR` and drove free space to 11 GiB. Two collection paths:
    ///   1. `atexit` removal for normal process exit.
    ///   2. A startup sweep (`sweepOrphanedIsolatedRoots`) for roots whose
    ///      owner died without running atexit — watchdog trips use `_exit`
    ///      BY DESIGN (a wedged MLX/Metal teardown must not block the
    ///      report), and SIGKILL/crashes skip teardown too. Ownership is a
    ///      `.owner.pid` marker written at creation; a sibling root is
    ///      collected when its recorded pid no longer exists. Concurrent
    ///      eval processes (the optimization loop's parallel remote lane)
    ///      are safe: their pids are alive, so their roots are skipped.
    @discardableResult
    public static func configureIsolatedRunStorage(for plan: EvalBootstrapPlan) -> URL? {
        guard OsaurusPaths.overrideRoot == nil else { return nil }

        // A strict run (agent-mode evals) never resolves, reads, or seeds
        // from the real root, and refuses to start outside the sandbox.
        let strict = EvalStrictIsolation.isRequested
        if strict { EvalStrictIsolation.enforceOrExit() }

        // Collect roots leaked by dead eval processes BEFORE adding our own.
        // Best-effort: a sweep failure must never block bootstrap.
        sweepOrphanedIsolatedRoots()

        // Resolve the REAL root before overriding it — every seeded path is
        // derived from it while `root()` still points at `~/.osaurus`.
        let realRoot: URL? = strict ? nil : OsaurusPaths.root()

        let root = EvalStrictIsolation.temporaryDirectory
            .appendingPathComponent("osaurus-evals-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )

        // Ownership marker + exit cleanup (see lifecycle note above). The
        // atexit hook only covers plain `exit()` paths (usage errors, help,
        // scorecard); the CLI's normal completion goes through
        // `shutdownAndExit` → `_exit`, which skips atexit BY DESIGN, so that
        // path calls `cleanupIsolatedRootForExit()` explicitly.
        try? String(ProcessInfo.processInfo.processIdentifier).write(
            to: root.appendingPathComponent(ownerPidMarkerName),
            atomically: true,
            encoding: .utf8
        )
        isolatedRootCleanupPath = root.path
        atexit {
            EvalBootstrap.cleanupIsolatedRootForExit()
        }

        if let realRoot {
            seedHostSnapshots(
                realRoot: realRoot,
                isolatedRoot: root,
                symlinkTools: plan.loadInstalledPlugins
            )
        }

        // Isolate the MODELS store too. `OsaurusPaths.overrideRoot` only
        // covers `~/.osaurus`; the models directory (`~/MLXModels` or the
        // user's bookmark) lives outside it, so before this seeding a
        // model-issued `osaurus_config` models prune deleted the user's REAL
        // weights mid-lane (observed 2026-08-22: Bonsai/Ornith/dealignai
        // wiped from `~/MLXModels` during a DefaultAgent run), and
        // model-download fixtures leaked junk dirs into the real store.
        // The isolated store holds one SYMLINK per model dir: reads and the
        // serving local model resolve through the links, while a delete
        // unlinks only the symlink and a download lands in the throwaway
        // root. An explicit `OSU_MODELS_DIR` from the caller still wins —
        // `DirectoryPickerService` checks env before this override — so we
        // skip the work when the caller already isolated the store.
        let modelsEnv = ProcessInfo.processInfo.environment["OSU_MODELS_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !strict, modelsEnv?.isEmpty ?? true {
            let realModels = DirectoryPickerService.effectiveModelsDirectory()
            let isolatedModels = seedIsolatedModelsDirectory(
                realModelsDirectory: realModels,
                isolatedRoot: root
            )
            isolatedModelsRepairSource = (real: realModels, isolatedRoot: root)
            DirectoryPickerService.setProcessModelsDirectoryOverride(isolatedModels)
        }

        OsaurusPaths.overrideRoot = root

        #if DEBUG
            StorageKeyManager.shared._setKeyForTesting(
                SymmetricKey(data: Data(repeating: 0xA5, count: 32))
            )
        #endif

        return root
    }

    /// Seed the isolated root with the host resources an eval run must still
    /// see. Everything else starts empty and is thrown away with the root.
    /// Read-only shares are SYMLINKS (deleting the root removes the link,
    /// never the target); config snapshots are COPIES so any write an eval
    /// triggers mutates the throwaway copy, not the user's file. Internal
    /// (not private) so the seeding contract is unit-testable against a
    /// fabricated "real" root without touching `OsaurusPaths.overrideRoot`.
    static func seedHostSnapshots(realRoot: URL, isolatedRoot: URL, symlinkTools: Bool) {
        let fm = FileManager.default

        // Plugin discovery scans `root()/Tools`. When this run loads
        // installed plugins, symlink the real Tools dir into the isolated
        // root so `PluginManager.loadAll()` still finds (and registers the
        // tools/skills of) the user's installed plugins, while the derived
        // search DBs are created fresh in temp. Read-only dylib scan — no
        // lock contention with a running host app, unlike the DBs.
        if symlinkTools {
            let realTools = realRoot.appendingPathComponent("Tools", isDirectory: true)
            if fm.fileExists(atPath: realTools.path) {
                try? fm.createSymbolicLink(
                    at: isolatedRoot.appendingPathComponent("Tools", isDirectory: true),
                    withDestinationURL: realTools
                )
            }
        }

        // Symlink the real external-models manifest into the isolated cache so
        // HF-cache / LM-Studio MLX models stay resolvable on the isolated path.
        // The manifest records absolute bundle paths, so reads resolve in
        // place; read-only — the eval LLM path never rescans or rewrites it.
        // Without it, an LLM run whose `--model` lives only in
        // `~/.cache/huggingface/hub` (e.g. `mlx-community/Qwen3-4B-4bit`)
        // would route to `.none` and error every case with `modelNotFound`.
        let realCache = realRoot.appendingPathComponent("cache", isDirectory: true)
        let realManifest = realCache.appendingPathComponent("external-models.json")
        if fm.fileExists(atPath: realManifest.path) {
            let isolatedCache = isolatedRoot.appendingPathComponent("cache", isDirectory: true)
            try? fm.createDirectory(at: isolatedCache, withIntermediateDirectories: true)
            try? fm.createSymbolicLink(
                at: isolatedCache.appendingPathComponent("external-models.json"),
                withDestinationURL: realManifest
            )
        }

        // COPY (never symlink) the config snapshots evals legitimately read:
        //   - chat.json: `--model auto` resolves the user's configured
        //     default model through `ChatConfigurationStore`.
        //   - sandbox.json: sandbox suites gate on `setupComplete`; without
        //     the snapshot every SandboxFrontier case silently skips with
        //     "sandbox setup incomplete on this host".
        //   - prefill-tuning.json: per-(model, machine) prefill step sizes
        //     measured by `osaurus bench --tune-prefill`. The production
        //     runtime applies these on every generation, so a hermetic run
        //     that drops them measures an untuned configuration the user
        //     never sees.
        //   - embedding.json: Model Defaults → Embedding Model. Capability,
        //     memory and knowledge search embed with the user's model; a run
        //     without it scores the built-in embedder instead.
        // A copy keeps the real files pristine when a run (or an executed
        // configure tool) writes them back — the write lands in the copy.
        let realConfig = realRoot.appendingPathComponent("config", isDirectory: true)
        let isolatedConfig = isolatedRoot.appendingPathComponent("config", isDirectory: true)
        // Migration provenance is part of the settings contract: without it,
        // explicit bundle defaults, fp16 heads, or cache choices may be reset
        // when the runtime store first loads the copied configuration.
        for fileName in [
            "chat.json", "sandbox.json", "prefill-tuning.json", "embedding.json",
            ".model-idle-residency-warm-default-migrated",
            ".server-runtime-cache-defaults-v2-migrated",
            ".server-runtime-paged-cache-default-off-v3-migrated",
            ".server-runtime-memory-safety-cache-defaults-v4-migrated",
            ".server-runtime-legacy-concurrency-migrated",
            "diffusion-defaults-migrated.marker",
            "tied-head-q6-default-migrated.marker",
        ] {
            let source = realConfig.appendingPathComponent(fileName)
            guard fm.fileExists(atPath: source.path) else { continue }
            try? fm.createDirectory(at: isolatedConfig, withIntermediateDirectories: true)
            try? fm.copyItem(at: source, to: isolatedConfig.appendingPathComponent(fileName))
        }

        // Residency lives outside server-runtime.json. Carry only this policy
        // and its migration marker, not host ports, exposure or auth settings.
        // Otherwise an explicit Keep Model Loaded profile silently becomes the
        // default idle policy, unloading between headless agent/tool rounds.
        let serverSource = realConfig.appendingPathComponent("server.json")
        if fm.fileExists(atPath: serverSource.path) {
            do {
                let object = try JSONSerialization.jsonObject(with: Data(contentsOf: serverSource))
                if let settings = object as? [String: Any],
                    settings["modelIdleResidencyPolicy"] != nil
                {
                    let keys: Set<String> = ["modelIdleResidencyPolicy", "_modelIdleResidencyPolicyVersion"]
                    let snapshot = settings.filter { keys.contains($0.key) }
                    try fm.createDirectory(at: isolatedConfig, withIntermediateDirectories: true)
                    try JSONSerialization.data(withJSONObject: snapshot).write(
                        to: isolatedConfig.appendingPathComponent("server.json"), options: .atomic)
                }
            } catch {
                FileHandle.standardError.write(Data(
                    "[evals] could not snapshot model residency policy: \(error)\n".utf8))
            }
        }

        let runtimeSource = realConfig.appendingPathComponent("server-runtime.json")
        if fm.fileExists(atPath: runtimeSource.path) {
            do {
                var settings = try JSONDecoder().decode(
                    VMLXServerRuntimeSettings.self, from: Data(contentsOf: runtimeSource))
                // Preserve the configured policy, never the host's writable
                // cache locations (which can also point outside realRoot).
                settings.cache.blockDisk.directory = isolatedRoot
                    .appendingPathComponent("cache/kv_v2", isDirectory: true).path
                settings.cache.legacyDisk.directory = isolatedRoot
                    .appendingPathComponent("cache/legacy-kv", isDirectory: true).path
                try fm.createDirectory(at: isolatedConfig, withIntermediateDirectories: true)
                try JSONEncoder().encode(settings).write(
                    to: isolatedConfig.appendingPathComponent("server-runtime.json"), options: .atomic)
                FileHandle.standardError.write(Data(
                    "[evals] inherited server-runtime settings; writable KV storage isolated\n".utf8))
            } catch {
                FileHandle.standardError.write(Data(
                    "[evals] could not snapshot server-runtime settings: \(error)\n".utf8))
            }
        }

        // The sandbox VM runtime (kernel, initfs, persisted rootfs, the
        // /workspace mount, bridge socket) is host-global BY DESIGN: boot
        // costs minutes and the container is shared with the host app, so
        // sandbox suites must reach the REAL container state. This is the
        // one deliberate isolation exception; user-context records (agents,
        // schedules, memory, …) stay isolated, and per-case sandbox-agent
        // cleanup (`cleanupSandboxCase`) still unprovisions VM-side state.
        let realContainer = realRoot.appendingPathComponent("container", isDirectory: true)
        if fm.fileExists(atPath: realContainer.path) {
            try? fm.createSymbolicLink(
                at: isolatedRoot.appendingPathComponent("container", isDirectory: true),
                withDestinationURL: realContainer
            )
        }
    }

    /// Build the isolated models store: `<isolatedRoot>/models/<owner>/` are
    /// REAL directories, each model directory inside them is a SYMLINK to the
    /// real one. Two-level mirroring matches the HF `owner/name` model-id
    /// layout that `ModelManager` scans:
    ///   - reads (catalog scan, `isDownloaded`, weight loading for the
    ///     serving local model) follow the links to the real weights;
    ///   - `FileManager.removeItem` on a model path removes the LINK, never
    ///     the target, so a models prune cannot destroy user weights;
    ///   - downloads create real directories inside the throwaway root and
    ///     die with it, instead of leaking fixture dirs into `~/MLXModels`.
    /// Top-level loose files are symlinked as-is. Internal (not private) so
    /// the deletion-safety contract is unit-testable against a fabricated
    /// real store.
    nonisolated static func seedIsolatedModelsDirectory(
        realModelsDirectory: URL,
        isolatedRoot: URL
    ) -> URL {
        let fm = FileManager.default
        let isolatedModels = isolatedRoot.appendingPathComponent("models", isDirectory: true)
        try? fm.createDirectory(at: isolatedModels, withIntermediateDirectories: true)

        guard
            let owners = try? fm.contentsOfDirectory(
                at: realModelsDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else { return isolatedModels }

        for owner in owners {
            let isDirectory =
                (try? owner.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            let mirrored = isolatedModels.appendingPathComponent(owner.lastPathComponent)
            guard isDirectory else {
                try? fm.createSymbolicLink(at: mirrored, withDestinationURL: owner)
                continue
            }
            try? fm.createDirectory(at: mirrored, withIntermediateDirectories: true)
            guard
                let models = try? fm.contentsOfDirectory(
                    at: owner,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )
            else { continue }
            for model in models {
                try? fm.createSymbolicLink(
                    at: mirrored.appendingPathComponent(model.lastPathComponent),
                    withDestinationURL: model
                )
            }
        }
        return isolatedModels
    }

    /// Where the isolated models store was seeded from, kept so a per-case
    /// repair can re-create symlinks a model-issued prune removed. Single
    /// assignment during bootstrap, read-only afterwards.
    nonisolated(unsafe) private static var isolatedModelsRepairSource:
        (real: URL, isolatedRoot: URL)?

    /// Re-seed any missing symlinks in the isolated models store. A models
    /// prune during a case unlinks symlinks (never real weights); without
    /// this repair the SERVING local model becomes unresolvable and every
    /// later case in the lane errors with `modelNotFound` — one flailing
    /// apply must not poison the rest of the run. Idempotent: existing links
    /// are left alone (`try?` create fails on collision), so per-case cost is
    /// one directory scan. No-op when the models store was not isolated by
    /// this process (explicit `OSU_MODELS_DIR` runs).
    nonisolated static func repairIsolatedModelsStore() {
        guard let source = isolatedModelsRepairSource else { return }
        _ = seedIsolatedModelsDirectory(
            realModelsDirectory: source.real,
            isolatedRoot: source.isolatedRoot
        )
    }

    /// Name of the pid marker each isolated root carries so a later process
    /// can tell a leak (owner dead) from a neighbor (owner alive).
    static let ownerPidMarkerName = ".owner.pid"

    /// Remove this process's own isolated root. Idempotent; safe from any
    /// isolation domain (pure filesystem work on an immutable global path).
    /// Called from the atexit hook AND explicitly from the CLI's
    /// `shutdownAndExit` (`_exit` skips atexit). The watchdog's `_exit` path
    /// deliberately does NOT call this: it must stay allocation-light and
    /// never risk blocking on a wedged filesystem — the next run's orphan
    /// sweep collects that root instead.
    nonisolated public static func cleanupIsolatedRootForExit() {
        guard let path = isolatedRootCleanupPath else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Prefix every isolated root shares under `temporaryDirectory`.
    static let isolatedRootPrefix = "osaurus-evals-"

    /// How old a MARKER-LESS root must be before the sweep may collect it.
    /// Marker-less roots can only come from binaries predating the marker
    /// scheme; one could belong to a still-running old-binary lane, and
    /// deleting a live process's config root mid-run corrupts that run. No
    /// eval run approaches 24h, so age is a safe liveness proxy there.
    static let markerlessRootMaxAge: TimeInterval = 24 * 60 * 60

    /// Remove sibling `osaurus-evals-*` roots whose owning process is gone.
    /// Covers the two exits that skip `atexit`: the case-watchdog's
    /// deliberate `_exit` and outright kills/crashes.
    static func sweepOrphanedIsolatedRoots(
        in directory: URL = EvalStrictIsolation.temporaryDirectory,
        now: Date = Date()
    ) {
        let fm = FileManager.default
        guard
            let entries = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsSubdirectoryDescendants]
            )
        else { return }

        for entry in entries where entry.lastPathComponent.hasPrefix(isolatedRootPrefix) {
            let marker = entry.appendingPathComponent(ownerPidMarkerName)
            if let raw = try? String(contentsOf: marker, encoding: .utf8),
                let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                // `kill(pid, 0)` = liveness probe (no signal delivered).
                // ESRCH → owner is gone → orphan. EPERM → some process with
                // that pid exists (not ours to kill) → conservatively keep.
                if kill(pid, 0) == 0 || errno == EPERM { continue }
            } else {
                // Marker-less (pre-marker binary): collect only once it is
                // old enough that no live run can still own it.
                let modified =
                    (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                guard let modified, now.timeIntervalSince(modified) > markerlessRootMaxAge
                else { continue }
            }
            try? fm.removeItem(at: entry)
        }
    }

    public static func run(_ plan: EvalBootstrapPlan) async {
        // Make the self-declared simulated-RAM target profile real before any
        // model loads. Must run BEFORE the KV-regime override so an explicit
        // OSAURUS_EVALS_DISK_L2_CAP_GB still wins over the profile's safe
        // default cap. Process-local; never persisted.
        applySimulatedMemoryProfileIfRequested()

        // Make the self-declared KV-cache regime real before any model loads
        // (so a "memory-only" run truly disables the disk-L2 lane instead of
        // inheriting the disk-L2 default). Process-local; never persisted.
        applyKVRegimeOverrideIfRequested()

        // Colocate the MLX Metal shader library beside this CLI binary
        // before any local model load. No-op for remote-only runs and
        // when the metallib is already present (see MLXMetallibBootstrap).
        MLXMetallibBootstrap.ensureBesideExecutable()

        if plan.loadInstalledPlugins {
            await EvalHostBootstrap.loadInstalledPlugins()
            return
        }

        if !plan.searchIndexScope.isEmpty {
            await initializeSearchIndices(plan.searchIndexScope)
        }
    }

    /// Safe default for the disk-L2 cap under a simulated constrained-RAM
    /// profile, when neither the user's settings nor
    /// `OSAURUS_EVALS_DISK_L2_CAP_GB` chose one. A 16 GB-class target machine
    /// is usually storage-constrained too, and `DiskCache` enforces the cap
    /// synchronously after every store, so 2 GB bounds cache growth without
    /// disabling the reuse lane the profile is supposed to measure.
    nonisolated static let simulatedProfileDefaultDiskL2CapGB: Double = 2

    /// Wire the self-declared `OSAURUS_EVALS_SIM_RAM_GB` target profile to the
    /// ACTUAL runtime memory-safety plan so a "simulated 16 GiB" run really
    /// enforces the load budget a 16 GiB machine would resolve, rather than
    /// recording a provenance label while the 48 GiB host math stays in force.
    ///
    /// HOW (production math only, no hidden gates): the resolved plan computes
    /// its load budget as `fraction × physicalMemory`, where `fraction` is the
    /// mode profile's default unless `memorySafety.customPhysicalMemoryFraction`
    /// (a documented user setting) overrides it. This override reads the base
    /// fraction back out of the production resolver, then sets
    /// `customPhysicalMemoryFraction = base × simulatedRAM / actualRAM`, so
    /// the resolved ABSOLUTE budget on this host equals the target machine's
    /// (e.g. Safe Auto 0.70 × 16 GiB = 11.2 GiB → 0.2333 × 48 GiB). Every
    /// consumer downstream (allocator limit, KV/prefix caps, refusal messages)
    /// sees it through the same resolver production uses.
    ///
    /// HONESTY BOUNDARIES (also why artifacts carry BOTH RAM values — see
    /// `RunEnvironment.simulatedRamMb`):
    ///   - proves the 16 GiB POLICY budget and lets footprint gates check
    ///     against it; does NOT prove real paging, compression, thermal, or
    ///     memory-pressure behavior — physical RAM is still the host's.
    ///   - Osaurus's advisory RAM feasibility signals (`checkRAMFeasibility`,
    ///     GPU-working-set banner) intentionally keep using real host memory:
    ///     they are advisory UI, and faking them would hide real-host errors.
    ///   - refuses to "simulate" MORE RAM than the host has: that would raise
    ///     the budget above physical memory and invite allocation failures
    ///     that say nothing about the target machine.
    /// Applied process-locally via `overrideSnapshotInMemory`; never persisted.
    static func applySimulatedMemoryProfileIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let simMb = RunEnvironment.simulatedRamMb(environment: env) else { return }
        let simBytes = UInt64(simMb) << 20
        let actualBytes = ProcessInfo.processInfo.physicalMemory
        guard actualBytes > 0 else { return }

        func warn(_ message: String) {
            FileHandle.standardError.write(Data("[evals] sim-RAM profile: \(message)\n".utf8))
        }

        switch simulatedMemoryProfileSettings(
            base: ServerRuntimeSettingsStore.snapshot(),
            simulatedBytes: simBytes,
            actualBytes: actualBytes
        ) {
        case .applied(let settings, let notes):
            ServerRuntimeSettingsStore.overrideSnapshotInMemory(settings)
            let line =
                "[evals] sim-RAM profile → \(simMb / 1024)GB (SIMULATED on \(actualBytes >> 30)GB host): "
                + "\(notes.joined(separator: "; ")) (process-local)\n"
            FileHandle.standardError.write(Data(line.utf8))
        case .rejected(let reason):
            warn(reason)
        }
    }

    /// Outcome of resolving a simulated target-RAM profile against the
    /// current settings — either the settings to pin (with human-readable
    /// notes for the log) or the reason the simulation is refused.
    enum SimulatedMemoryProfileResolution: Equatable {
        case applied(VMLXServerRuntimeSettings, notes: [String])
        case rejected(reason: String)
    }

    /// Pure profile math for `applySimulatedMemoryProfileIfRequested`,
    /// separated so the boundary conditions (larger-than-host refusal,
    /// non-fraction budget, explicit-cap precedence) are unit-testable
    /// without touching process environment or the settings store.
    nonisolated static func simulatedMemoryProfileSettings(
        base: VMLXServerRuntimeSettings,
        simulatedBytes: UInt64,
        actualBytes: UInt64
    ) -> SimulatedMemoryProfileResolution {
        guard simulatedBytes < actualBytes else {
            return .rejected(
                reason:
                    "simulated RAM \(simulatedBytes >> 30)GB ≥ host RAM \(actualBytes >> 30)GB "
                    + "— ignored (cannot simulate a larger machine; label stays provenance-only)"
            )
        }

        let plan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(for: base)
        guard case .fraction(let baseFraction) = plan.loadConfiguration.memoryLimit,
            baseFraction > 0
        else {
            return .rejected(
                reason:
                    "resolved load budget is not a physical-memory fraction "
                    + "(mode=\(base.memorySafety.mode.rawValue)) — cannot scale; "
                    + "label stays provenance-only"
            )
        }

        var settings = base
        let scaledFraction = baseFraction * Double(simulatedBytes) / Double(actualBytes)
        settings.memorySafety.customPhysicalMemoryFraction = scaledFraction

        var notes = [
            String(
                format: "customPhysicalMemoryFraction=%.4f (base %.2f × %dGB / %dGB → budget %.1fGB)",
                scaledFraction,
                baseFraction,
                Int(simulatedBytes >> 30),
                Int(actualBytes >> 30),
                baseFraction * Double(simulatedBytes) / Double(1 << 30)
            )
        ]

        // Safe disk-L2 default for the constrained profile; an explicit
        // OSAURUS_EVALS_DISK_L2_CAP_GB (applied after this, in
        // applyKVRegimeOverrideIfRequested) or a user-configured cap wins.
        if settings.cache.blockDisk.maxSizeGB == nil,
            settings.cache.blockDisk.maxSizePercent == nil
        {
            settings.cache.blockDisk.maxSizeGB = simulatedProfileDefaultDiskL2CapGB
            notes.append(
                "blockDisk.maxSizeGB=\(simulatedProfileDefaultDiskL2CapGB) (profile default)"
            )
        }

        return .applied(settings, notes: notes)
    }

    /// Sentinel disk-KV directory that can never be a writable directory
    /// (`/dev/null` is a character device, so no subdirectory under it can be
    /// created or written). Pointing the cache disk dir here trips the
    /// documented memory-only degradation in
    /// `ModelRuntime.buildCacheCoordinatorConfig` (`!diskDirUsable` →
    /// `enableDiskCache = false`) WITHOUT disabling the in-memory prefix lane.
    static let memoryOnlyKVSentinelDir = "/dev/null/osaurus-evals-memory-only-kv"

    /// Wire the self-declared `OSAURUS_EVALS_KV_REGIME` provenance label to the
    /// ACTUAL runtime cache config so a "memory-only" run really runs
    /// memory-only (disk-L2 off) rather than silently inheriting the disk-L2
    /// default. Applied process-locally via `overrideSnapshotInMemory` so it
    /// never persists to the user's saved server settings. Unknown labels stay
    /// provenance-only (no runtime change). This keeps the recorded regime
    /// honest — the column in `history.jsonl` now matches what actually ran.
    ///
    /// IMPORTANT — why we move the disk *directory* rather than flip
    /// `blockDisk.enabled`: `buildCacheCoordinatorConfig` rebuilds the cache
    /// from `settings.resolvedMemorySafetyPlan(host:).cache`, and that resolved
    /// plan FORCES `blockDisk.enabled = true` whenever `prefix.enabled` is on
    /// (vmlx `ServerRuntimeSettings.resolvedMemorySafetyPlan`, the shipped
    /// prefix→L2-spillover coupling). So toggling the `.enabled` flag here is
    /// silently overwritten and the disk-L2 lane still writes `kv_v2`. The
    /// resolved plan does NOT touch the disk *directory*, so redirecting it to
    /// an unwritable sentinel is the only honest, prefix-preserving way to get
    /// the documented memory-only regime — the same regime the committed
    /// `perf-ram-baseline.md` (Qwen) was measured under.
    static func applyKVRegimeOverrideIfRequested() {
        let env = ProcessInfo.processInfo.environment
        let regimeRaw = env["OSAURUS_EVALS_KV_REGIME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Orthogonal paged-KV A/B knob: engages vmlx's paged prefix-cache lane
        // (`usePagedCache = prefix.enabled && pagedKV.enabled`). vmlx ships
        // `VMLXPagedKVCacheSettings.enabled = false`, so without this the eval
        // decode never exercises the paged path and the pagedStats prefix-hit
        // counters stay 0.
        //
        // NOTE: for rotating-window families (e.g. Gemma-4) this knob is a
        // structural no-op — `BatchEngine` flags the heterogeneous cache
        // `isPagedIncompatible`, the paged tier is skipped, and the prefix
        // counter reads 0/0 by design (their reuse lane is disk-L2, not paged).
        // Still effective for pure full-attention families. Full trace:
        // `perf-gemma4-12b-mxfp8-baseline.md` Lever 1.
        let pagedRaw = env["OSAURUS_EVALS_PAGED_KV"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Bounded disk-L2 cap A/B knob (GB). The disk-L2 lane is Gemma-4's only
        // reuse lane, but its resolved-default cap is 10 GB — too high for a
        // host without tens of GB free (Lever 2 wrote 9.6 GB in ~90 s before it
        // tripped the cap). `DiskCache._evictIfNeededLocked` enforces the cap
        // SYNCHRONOUSLY after every store, so a low cap (e.g. 2) bounds growth
        // to ≤ cap + one entry — making a SAFE disk-L2 reuse A/B possible.
        let diskCapRaw = env["OSAURUS_EVALS_DISK_L2_CAP_GB"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            (regimeRaw?.isEmpty == false) || (pagedRaw?.isEmpty == false)
                || (diskCapRaw?.isEmpty == false)
        else { return }

        var settings = ServerRuntimeSettingsStore.snapshot()
        let before = settings
        var notes: [String] = []

        switch regimeRaw {
        case "memory-only", "memory", "mem":
            // Redirect BOTH disk-KV lanes to an unwritable sentinel so the disk
            // dir resolves as non-writable and the coordinator degrades to
            // memory-only. `prefix.enabled` stays on, so in-memory prefix reuse
            // (the warm-prefill / TTFT-collapse signal) is preserved — this is
            // the supported "disk dir unwritable" degradation, not a settings
            // hack the resolved plan can undo.
            settings.cache.blockDisk.directory = Self.memoryOnlyKVSentinelDir
            settings.cache.legacyDisk.directory = Self.memoryOnlyKVSentinelDir
            notes.append("regime=memory-only (blockDisk.dir=\(Self.memoryOnlyKVSentinelDir))")
        case "disk-l2", "disk", "block-disk", "disk+memory":
            // Explicitly engage the disk-L2 spillover lane (this is also the
            // resolved-plan default when prefix is on, but stating it keeps the
            // provenance label honest against the runtime).
            settings.cache.blockDisk.enabled = true
            notes.append("regime=disk-l2 (blockDisk.enabled=true)")
        case .some(let other) where !other.isEmpty:
            notes.append("regime='\(other)' provenance-only (no runtime change)")
        default:
            break
        }

        switch pagedRaw {
        case "on", "1", "true", "enabled":
            settings.cache.pagedKV.enabled = true
            notes.append("pagedKV.enabled=true")
        case "off", "0", "false", "disabled":
            settings.cache.pagedKV.enabled = false
            notes.append("pagedKV.enabled=false")
        case .some(let other) where !other.isEmpty:
            notes.append("pagedKV='\(other)' ignored (use on/off)")
        default:
            break
        }

        if let diskCapRaw, !diskCapRaw.isEmpty {
            if let capGB = Double(diskCapRaw), capGB > 0 {
                // `blockDisk.maxSizeGB` flows to `CacheCoordinatorConfig.diskCacheMaxGB`
                // → `DiskCache.maxSizeBytes`, enforced after every store. Bounds
                // the disk-L2 lane for a safe reuse A/B on a constrained host.
                //
                // The percent MUST be cleared: resolution is percent-then-GB,
                // and schema v3 stamps 10% onto every install. Leaving it set
                // would silently ignore this explicit cap and run the lane at
                // 10% of the host disk instead — every cap-sensitive A/B would
                // compare two runs that were never actually capped differently.
                settings.cache.blockDisk.maxSizePercent = nil
                settings.cache.blockDisk.maxSizeGB = capGB
                notes.append("blockDisk.maxSizeGB=\(capGB) (percent cleared so GB wins)")
            } else {
                notes.append("diskL2Cap='\(diskCapRaw)' ignored (use a positive GB number)")
            }
        }

        guard settings != before else {
            if !notes.isEmpty {
                FileHandle.standardError.write(
                    Data("[evals] KV override (no-op): \(notes.joined(separator: "; "))\n".utf8)
                )
            }
            return
        }
        ServerRuntimeSettingsStore.overrideSnapshotInMemory(settings)
        FileHandle.standardError.write(
            Data("[evals] KV override → \(notes.joined(separator: "; ")) (process-local)\n".utf8)
        )
    }

    /// The embedding model this process resolved at launch, for
    /// `RunEnvironment.embeddingModel`.
    public static var embeddingModelLabel: String {
        let state = EmbeddingService.launchState
        if let profile = state.profile { return profile.modelId }
        return "\(state.requestedModelId) (unavailable)"
    }

    /// Bring up the search indices used by `CapabilitySearchEvaluator`
    /// without scanning or dlopen-ing installed native plugins.
    private static func initializeSearchIndices(_ scope: EvalSearchIndexBootstrapScope) async {
        // Every search lane needs the shared embedder; warn loudly up
        // front if it's missing rather than silently building empty
        // vector indices that make capability_search look broken.
        EmbeddingService.ensureModelPresent()

        if scope.tools {
            try? ToolDatabase.shared.open()
            await ToolSearchService.shared.initialize()
            await ToolIndexService.shared.syncFromRegistry()
        }

        if scope.methods {
            try? MethodDatabase.shared.open()
            await MethodSearchService.shared.initialize()
        }

        if scope.skills {
            await SkillManager.shared.refresh()
            await SkillSearchService.shared.initialize()
            await SkillSearchService.shared.rebuildIndex()
        }
    }

}

public extension EvalSuite {
    /// True when any selected case explicitly requires an installed native
    /// plugin (`fixtures.requirePlugins`). Drives the automatic plugin
    /// bootstrap so plugin-gated cases (e.g. the capability_claims browser
    /// cases) actually run instead of skipping as "missing plugins" when the
    /// plugin is installed on disk.
    func selectedCasesRequireInstalledPlugins(filter: String?) -> Bool {
        selectedCases(filter: filter).contains {
            !($0.fixtures.requirePlugins?.isEmpty ?? true)
        }
    }

    /// Search indices are only useful for cases that will reach the search
    /// evaluator. Without plugin bootstrap, plugin-required cases skip before
    /// searching, so a filtered run of those cases should not block on index IO.
    func needsSearchIndicesWithoutPluginBootstrap(filter: String?) -> Bool {
        !searchIndexBootstrapScopeWithoutPluginBootstrap(filter: filter).isEmpty
    }

    /// Returns the minimum search-index lanes needed by selected cases.
    /// Plugin-required cases are ignored here because they skip before
    /// `CapabilitySearchEvaluator.evaluate` when installed plugins were not
    /// loaded, so their expected lanes cannot affect the report.
    func searchIndexBootstrapScopeWithoutPluginBootstrap(
        filter: String?
    ) -> EvalSearchIndexBootstrapScope {
        var needsTools = false
        var needsMethods = false
        var needsSkills = false

        for testCase in selectedCases(filter: filter) {
            guard testCase.domain == "capability_search" else { continue }
            guard testCase.fixtures.requirePlugins?.isEmpty ?? true else { continue }

            let expect = testCase.expect.capabilitySearch
            needsTools = needsTools || expect?.expectedTools != nil
            needsMethods =
                needsMethods
                || expect?.expectedMethods != nil
                || !(testCase.fixtures.seedMethods?.isEmpty ?? true)
            needsSkills =
                needsSkills
                || expect?.expectedSkills != nil
                || !(expect?.forbiddenSkills?.isEmpty ?? true)
                || testCase.fixtures.seedSkillsDirectory != nil
        }

        return EvalSearchIndexBootstrapScope(
            tools: needsTools,
            methods: needsMethods,
            skills: needsSkills
        )
    }

    private func selectedCases(filter: String?) -> [EvalCase] {
        cases.filter { EvalCaseFilter.matches(caseID: $0.id, filter: filter) }
    }
}
