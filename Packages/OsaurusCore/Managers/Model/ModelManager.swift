//
//  ModelManager.swift
//  osaurus
//
//  Created by Terence on 8/17/25.
//

import Combine
import Darwin
import Foundation
import MLXLLM
import SwiftUI
import os

extension Notification.Name {
    /// Posted when local model list changes (download completed, model deleted)
    static let localModelsChanged = Notification.Name("localModelsChanged")
}

enum ModelListTab: String, CaseIterable, AnimatedTabItem {
    /// Models the user owns locally (includes active downloads). Listed
    /// first so returning users land on their own models.
    case downloaded = "On Device"

    /// Full catalog rendered as a Recommended carousel + a newest-first grid.
    /// Image models live in the dedicated Images pane; the catalog links to
    /// it inline instead of carrying a fake hand-off tab.
    case all = "Catalog"

    /// Display name for the tab (required by AnimatedTabItem)
    var title: String {
        switch self {
        case .downloaded: return L("On Device")
        case .all: return L("Catalog")
        }
    }
}

/// Manages MLX model catalog, discovery, and resolution.
/// Download orchestration is handled by ModelDownloadService.
@MainActor
public final class ModelManager: NSObject, ObservableObject {
    static let shared: ModelManager = {
        let manager = ModelManager()
        manager.ownsModelUpdatePolling = true
        if !RuntimeEnvironment.isUnderTests { manager.restartModelUpdatePolling() }
        return manager
    }()

    /// Diagnostics logger usable from the `nonisolated static` discovery paths.
    nonisolated static let discoveryLog = Logger(
        subsystem: "com.dinoki.osaurus",
        category: "ModelManager.discovery"
    )

    let downloadService = ModelDownloadService.shared

    /// State for filtering the model list
    struct ModelFilterState: Equatable {
        enum ModelTypeFilter: Equatable {
            case all, llm, vlm

            var isVLM: Bool { self == .vlm }
            var isLLM: Bool { self == .llm }
        }

        var typeFilter: ModelTypeFilter = .all
        var sizeCategory: SizeCategory? = nil
        var family: String? = nil
        var paramCategory: ParamCategory? = nil
        var performance: PerformanceFilter? = nil

        enum SizeCategory: String, CaseIterable, Identifiable {
            case small = "Small (<2 GB)"
            case medium = "Medium (2-4 GB)"
            case large = "Large (4 GB+)"
            var id: String { rawValue }

            var displayName: String {
                switch self {
                case .small: return L("Small (<2 GB)")
                case .medium: return L("Medium (2-4 GB)")
                case .large: return L("Large (4 GB+)")
                }
            }

            func matches(bytes: Int64?) -> Bool {
                guard let bytes = bytes else { return false }
                let gb = Double(bytes) / (1024 * 1024 * 1024)
                switch self {
                case .small: return gb < 2.0
                case .medium: return gb >= 2.0 && gb < 4.0
                case .large: return gb >= 4.0
                }
            }
        }

        enum ParamCategory: String, CaseIterable, Identifiable {
            case small = "<1B"
            case medium = "1-3B"
            case large = "3B+"
            var id: String { rawValue }

            func matches(billions: Double?) -> Bool {
                guard let b = billions else { return false }
                switch self {
                case .small: return b < 1.0
                case .medium: return b >= 1.0 && b <= 3.0
                case .large: return b > 3.0
                }
            }
        }

        /// Filters the list by `MLXModel.compatibility(totalMemoryGB:)` —
        /// the same hardware-fit assessment used for the per-row
        /// "Runs Well / Memory May Be Tight / Not Recommended" badges. Exposes the
        /// already-computed attribute rather than introducing a new one.
        /// When `totalMemoryGB == 0` (monitor hasn't reported yet) this
        /// filter is treated as a no-op so the list isn't emptied during
        /// startup — `compatibility` returns `.unknown` without the
        /// hardware info and we let everything through until we know.
        enum PerformanceFilter: String, CaseIterable, Identifiable {
            /// Only include models whose `compatibility` is `.compatible`
            /// (working set at or below 85 % of the GPU memory budget).
            case runsWell = "Runs well"
            /// Only include models whose `compatibility` is `.tight`
            /// (working set between 85 % and 110 % of the GPU memory budget).
            case tightFit = "Memory may be tight"
            /// Exclude models whose advisory `compatibility` is `.tooLarge`
            /// (working set above 110 % of the GPU memory budget — macOS would
            /// page the weights). This filter is user-selected catalog triage
            /// only; runtime load/download does not block RAM pressure from
            /// this estimate.
            case hideTooLarge = "Hide not recommended"

            var id: String { rawValue }

            var displayName: String {
                switch self {
                case .runsWell: return ModelCompatibility.compatible.displayName
                case .tightFit: return ModelCompatibility.tight.displayName
                case .hideTooLarge: return L("Hide not recommended")
                }
            }

            func matches(_ model: MLXModel, totalMemoryGB: Double) -> Bool {
                guard totalMemoryGB > 0 else { return true }
                let compat = model.compatibility(totalMemoryGB: totalMemoryGB)
                switch self {
                case .runsWell:
                    return compat == .compatible
                case .tightFit:
                    return compat == .tight
                case .hideTooLarge:
                    return compat != .tooLarge
                }
            }
        }

        var isActive: Bool {
            typeFilter != .all
                || sizeCategory != nil
                || family != nil
                || paramCategory != nil
                || performance != nil
        }

        mutating func reset() {
            typeFilter = .all
            sizeCategory = nil
            family = nil
            paramCategory = nil
            performance = nil
        }

        /// Apply all filters to a model list. `totalMemoryGB` is only
        /// consulted when the Performance filter is active; pass `0` to
        /// fall through for the other filter dimensions (a reasonable
        /// default when the caller has no `SystemMonitorService` on hand,
        /// e.g. during unit tests). The Performance filter itself no-ops
        /// when `totalMemoryGB <= 0` so the list stays intact.
        func apply(to models: [MLXModel], totalMemoryGB: Double = 0) -> [MLXModel] {
            models.filter { model in
                switch typeFilter {
                case .all: break
                case .vlm: if !model.isVLM { return false }
                case .llm: if model.isVLM { return false }
                }
                if let sizeCat = sizeCategory, !sizeCat.matches(bytes: model.totalSizeEstimateBytes) {
                    return false
                }
                if let fam = family, model.family != fam { return false }
                if let paramCat = paramCategory, !paramCat.matches(billions: model.parameterCountBillions) {
                    return false
                }
                if let perf = performance, !perf.matches(model, totalMemoryGB: totalMemoryGB) {
                    return false
                }
                return true
            }
        }
    }

    // MARK: - Published Properties
    @Published var availableModels: [MLXModel] = []
    @Published var isLoadingModels: Bool = false
    @Published private(set) var imageSearchRepoId: String?
    @Published var suggestedModels: [MLXModel] = ModelManager.curatedSuggestedModels
    @Published var manifestChecks: [String: ModelManifestCheck] = [:]
    @Published var manifestChecksInFlight: Set<String> = []
    var pendingManifestChecks: [String: MLXModel] = [:]
    @Published var automaticallyChecksModelUpdates =
        UserDefaults.standard.object(forKey: "AutomaticallyCheckModelUpdates") as? Bool ?? true
    {
        didSet {
            UserDefaults.standard.set(automaticallyChecksModelUpdates, forKey: "AutomaticallyCheckModelUpdates")
            restartModelUpdatePolling()
        }
    }
    var ownsModelUpdatePolling = false
    var modelUpdatePollingTask: Task<Void, Never>?
    let automaticModelUpdateSweep = ModelUpdateSweep()

    /// True while a refresh of the OsaurusAI org listing is in flight. Drives
    /// the spinner on the Recommended tab's refresh button.
    @Published var isLoadingSuggested: Bool = false

    var modelsDirectory: URL {
        return DirectoryPickerService.shared.effectiveModelsDirectory
    }

    private var cancellables = Set<AnyCancellable>()
    private var remoteSearchTask: Task<Void, Never>? = nil

    /// Test-only knob: when `true`, the constructor does NOT kick off the
    /// background OsaurusAI HF org fetch. Production code never sets this;
    /// tests that exercise `applyOsaurusOrgFetch(...)` flip it on so the
    /// async HF response can't race with their assertions and replace
    /// injected entries with whatever HF currently lists.
    nonisolated(unsafe) static var skipBackgroundOrgFetchForTests: Bool = false

    // MARK: - Initialization
    override init() {
        super.init()

        loadAvailableModels()

        NotificationCenter.default.publisher(for: .localModelsChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshDownloadStates()
                Task {
                    await self?.refreshCachedManifestLocalState()
                    await self?.refreshAutomaticModelUpdates()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: LocalRuntimeBackendStore.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MLXModelDownloadCache.invalidateAll()
                Self.invalidateLocalModelsCache()
                if !RuntimeEnvironment.isUnderTests && !Self.skipBackgroundOrgFetchForTests {
                    Task.detached(priority: .utility) {
                        ExternalModelLocator.rescan()
                    }
                }
                self?.refreshDownloadStates()
            }
            .store(in: &cancellables)

        // Download progress publishes are coalesced at the source
        // (`ModelDownloadService.shouldPublishProgress`), so forward as-is.
        downloadService.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        // Pull the OsaurusAI HF org listing once on launch so newly published
        // models surface in the Recommended tab without requiring a code push.
        if !Self.skipBackgroundOrgFetchForTests {
            Task { [weak self] in await self?.loadOsaurusAIOrgModels() }

            // Discover external bundles (HF cache, LM Studio, custom folders) off the main
            // thread. `rescan()` posts `.localModelsChanged` when the set
            // changes, which re-runs `refreshDownloadStates()` to merge them.
            Task.detached(priority: .utility) {
                ExternalModelLocator.rescan()
            }
        }
    }

    // MARK: - Public Methods

    /// Load popular MLX models
    func loadAvailableModels() {
        // Seed sizes synchronously from the on-disk cache so the first
        // paint shows last-known-accurate download sizes even offline.
        // Sizes normally come from the OsaurusAI org refresh / on-demand
        // estimate and persist in `ModelSizeCache`. A model whose mixed
        // precision cannot be inferred from its id may carry a bootstrap size;
        // a cached Hub measurement still replaces it here.
        let curated = Self.curatedSuggestedModels.map { model in
            model.withDownloadSize(ModelSizeCache.bytes(forId: model.id))
                .withWeightSize(ModelSizeCache.bytes(forId: ModelSSDResidency.weightFilesCacheKey(model.id)))
                .withSSDResidentBytes(ModelSSDResidency.cachedBytes(repoId: model.id))
        }

        suggestedModels = curated
        availableModels = curated
        downloadService.syncStates(for: availableModels + suggestedModels)
        let registry = Self.registryModels()
        mergeAvailable(with: registry)

        // Discover locally downloaded models off the main thread. The scan
        // runs on a background queue but `discoverLocalModels()` blocks the
        // caller waiting for it (up to a 10s limit), and this runs inside the
        // synchronous `ModelManager.shared` init forced on the main thread at
        // launch — long enough on a cold disk to trip the app-hang watchdog.
        // Merge the results back on the main actor when they land. The wait
        // is pushed off-main by `discoverLocalModelsOffMain()`; this `Task`
        // stays main-actor isolated so `self` never crosses actor boundaries.
        Task { [weak self] in
            let localModels = await Self.discoverLocalModelsOffMain()
            guard let self else { return }
            self.mergeAvailable(
                with: localModels,
                refreshLocalInstallationMetadata: true
            )
            self.refreshTotalDownloadedSize()
        }

        isLoadingModels = false

        let allModels = availableModels + suggestedModels
        Task { [downloadService] in
            await downloadService.topUpCompletedModels(allModels)
        }
    }

    /// Re-evaluate download states for all known models against the current
    /// effective models directory. Called when the user changes the storage
    /// location so the UI reflects which models exist at the new path.
    func refreshDownloadStates() {
        let models = availableModels + suggestedModels
        // Warm each model's on-disk cache and discover local models off the
        // main thread, then apply published state on main. Both otherwise run a
        // `contentsOfDirectory` scan on the main thread per refresh. The
        // off-main step captures only Sendable values (no `self`) and returns
        // its result, so nothing isolated crosses the task boundary.
        Task { @MainActor [weak self] in
            let localModels = await Task.detached(priority: .utility) { () -> [MLXModel] in
                for model in models { _ = model.isDownloaded }
                return ModelManager.discoverLocalModels()
            }.value
            guard let self else { return }
            self.downloadService.syncStates(for: models)
            self.mergeAvailable(
                with: localModels,
                refreshLocalInstallationMetadata: true
            )
            self.refreshTotalDownloadedSize()
        }
    }

    /// Re-sum the on-disk size of the installed inventory. Runs after every
    /// local-discovery merge (launch scan, `.localModelsChanged`) so the
    /// Models page header sizes exactly the set it counts beside it. The
    /// candidates are captured here on the main actor; the probe and the
    /// directory walk run off it inside the service.
    func refreshTotalDownloadedSize() {
        downloadService.refreshTotalDownloadedSize(inventoryCandidates: deduplicatedModels())
    }

    /// Fetch MLX-compatible models from Hugging Face and merge into availableModels.
    /// If searchText is empty, fetches top repos from `mlx-community`. Otherwise performs a broader query.
    func fetchRemoteMLXModels(searchText: String) {
        // Cancel any in-flight search
        remoteSearchTask?.cancel()

        // Mark loading to show spinner if needed
        isLoadingModels = true
        imageSearchRepoId = nil

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        remoteSearchTask = Task { [weak self] in
            guard let self else { return }

            // Diffusers/mflux bundles intentionally have nested configs, not
            // the root config required by the language-model downloader.
            if let directId = Self.parseHuggingFaceRepoId(from: query), !directId.isEmpty,
                (!Self.isGGUFRepo(id: directId) || Self.allowsGGUFCatalogRepos)
            {
                let isImage = await ImageModelDownloadService.isImageRepo(directId)
                guard !Task.isCancelled else { return }
                if isImage {
                    self.imageSearchRepoId = directId
                    self.availableModels.removeAll { $0.id.caseInsensitiveCompare(directId) == .orderedSame }
                    self.isLoadingModels = false
                    return
                }
                if !self.findExistingModel(id: directId).found {
                    self.insertModel(
                        MLXModel(
                            id: directId,
                            name: ModelMetadataParser.friendlyName(from: directId),
                            description: L("Imported from input"),
                            downloadURL: "https://huggingface.co/\(directId)",
                            downloadSizeBytes: ModelSizeCache.bytes(forId: directId),
                            weightSizeBytes: ModelSizeCache.bytes(
                                forId: ModelSSDResidency.weightFilesCacheKey(directId)),
                            ssdResidentBytes: ModelSSDResidency.cachedBytes(repoId: directId)
                        )
                    )
                }
            }

            // Build candidate URLs
            let limit = 100
            var urls: [URL] = []
            // Always query mlx-community
            if let url = Self.makeHFModelsURL(author: "mlx-community", search: query, limit: limit) {
                urls.append(url)
            }
            // Additional default seeds to find MLX repos outside mlx-community when query is empty
            let defaultSeeds = ["mlx", "mlx 4bit", "MLX"]
            if query.isEmpty {
                for seed in defaultSeeds {
                    if let url = Self.makeHFModelsURL(author: nil, search: seed, limit: limit) {
                        urls.append(url)
                    }
                }
            } else {
                // Broader search across all repos when query present
                if let url = Self.makeHFModelsURL(author: nil, search: query, limit: limit) {
                    urls.append(url)
                }
            }

            // Fetch in parallel
            let results: [[HFModel]] = await withTaskGroup(of: [HFModel].self) { group in
                for u in urls { group.addTask { (try? await Self.requestHFModels(at: u)) ?? [] } }
                var collected: [[HFModel]] = []
                for await arr in group { collected.append(arr) }
                return collected
            }
            guard !Task.isCancelled else { return }

            var byId: [String: HFModel] = [:]
            for arr in results { for m in arr { byId[m.id] = m } }

            let allow = Self.sdkSupportedModelIds()
            let allowedMapped: [MLXModel] = byId.values.compactMap { hf in
                guard allow.contains(hf.id.lowercased()),
                    Self.isChatCatalogEligible(id: hf.id, pipelineTag: hf.pipeline_tag, tags: hf.tags),
                    (!Self.isGGUFRepo(id: hf.id, tags: hf.tags) || Self.allowsGGUFCatalogRepos)
                else {
                    return nil
                }
                return MLXModel(
                    id: hf.id,
                    name: ModelMetadataParser.friendlyName(from: hf.id),
                    description: "Discovered on Hugging Face",
                    downloadURL: "https://huggingface.co/\(hf.id)",
                    downloadSizeBytes: ModelSizeCache.bytes(forId: hf.id),
                    weightSizeBytes: ModelSizeCache.bytes(
                        forId: ModelSSDResidency.weightFilesCacheKey(hf.id)),
                    ssdResidentBytes: ModelSSDResidency.cachedBytes(repoId: hf.id),
                    releasedAt: Self.parseHFTimestamp(hf.lastModified),
                    downloads: hf.downloads
                )
            }

            self.mergeAvailable(with: allowedMapped)
            self.isLoadingModels = false
        }
    }

    /// Resolve or construct an MLXModel by Hugging Face repo id (e.g., "mlx-community/Qwen3-1.7B-4bit").
    /// Returns nil if the repo id does not appear MLX-compatible.
    func resolveModel(byRepoId repoId: String) -> MLXModel? {
        let trimmed = repoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let probe = MLXModel(id: trimmed, name: "", description: "", downloadURL: "")
        if probe.isDownloaded {
            if let existing = findExistingModel(id: trimmed).model { return existing }
            let resolvedDir = probe.localDirectory.resolvingSymlinksInPath()
            let localModel = MLXModel(
                id: trimmed,
                name: ModelMetadataParser.friendlyName(from: trimmed),
                description: L("Local model (detected)"),
                downloadURL: "https://huggingface.co/\(trimmed)",
                downloadSizeBytes: MLXModel.localBundleDownloadSizeBytes(at: resolvedDir)
                    ?? MLXModel.localBundleWeightSizeBytes(at: resolvedDir),
                weightSizeBytes: MLXModel.localBundleWeightSizeBytes(at: resolvedDir),
                ssdResidentBytes: ModelSSDResidency.localSSDResidentBytes(at: resolvedDir),
                modelType: VLMDetection.readModelType(at: resolvedDir)
            )
            insertModel(localModel)
            return localModel
        }

        if let existing = findExistingModel(id: trimmed).model {
            if !availableModels.contains(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                insertModel(existing)
            }
            return existing
        }

        // OsaurusAI repos must already be in the registry (curated or org-fetched)
        // if we fell through `findExistingModel` above, this OsaurusAI id is unknown so reject
        if trimmed.lowercased().hasPrefix("osaurusai/") { return nil }

        guard trimmed.lowercased().hasPrefix("mlx-community/")
            || Self.nameLooksLikeMLX(trimmed)
            || (Self.allowsGGUFCatalogRepos && Self.isGGUFRepo(id: trimmed))
        else { return nil }

        let model = MLXModel(
            id: trimmed,
            name: ModelMetadataParser.friendlyName(from: trimmed),
            description: "Imported from deeplink",
            downloadURL: "https://huggingface.co/\(trimmed)"
        )
        insertModel(model)
        return model
    }

    /// Resolve a model only if the Hugging Face repository is MLX-compatible.
    /// Policy:
    ///   - `mlx-community/*`: trust the org; HF compat check confirms.
    ///   - `OsaurusAI/*`: public repos must already exist in the registry;
    ///     authenticated private repos may be imported directly.
    ///   - Other orgs: authenticated HF metadata must confirm MLX compatibility.
    ///     Private repos may use their actual file layout instead of a public
    ///     naming/tag convention.
    func resolveModelIfMLXCompatible(byRepoId repoId: String) async -> MLXModel? {
        if case .model(let model) = await resolveModelForDeepLink(byRepoId: repoId) { return model }
        return nil
    }

    /// Outcome of resolving a repo id that arrived from outside the catalog
    /// (a `huggingface://` / `osaurus://open_from_hf` link or a pasted id).
    enum DeepLinkResolution {
        case model(MLXModel)
        case image(repoId: String)
        /// The Hub or the bundle rejected the repo; see the failure for why.
        case unsupported(HuggingFaceService.MLXCompatibility.Failure)
        /// A public OsaurusAI repo that is not in the curated registry. Other
        /// product bundles live in that org and must not enter this catalog.
        case registryGated
    }

    /// Resolves a repo id for the import flow, inserting it into the catalog
    /// when the Hub says it is an MLX bundle the user can read.
    func resolveModelForDeepLink(byRepoId repoId: String) async -> DeepLinkResolution {
        let trimmed = repoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unsupported(.notFound) }

        // Check the actual layout even for a cached catalog entry: older
        // versions could insert an image repo into the language-model list.
        if await ImageModelDownloadService.isImageRepo(trimmed) {
            ImageModelDownloadService.shared.offer(repoId: trimmed)
            return .image(repoId: trimmed)
        }

        if let existing = findExistingModel(id: trimmed).model { return .model(existing) }

        let lower = trimmed.lowercased()
        let compatibility = await HuggingFaceService.shared.mlxCompatibility(repoId: trimmed)
        guard compatibility.isCompatible else {
            return .unsupported(compatibility.failure ?? .notMLX)
        }
        if lower.hasPrefix("osaurusai/"), !compatibility.isPrivate {
            return .registryGated
        }

        let model = MLXModel(
            id: trimmed,
            name: ModelMetadataParser.friendlyName(from: trimmed),
            description: "Imported from deeplink",
            downloadURL: "https://huggingface.co/\(trimmed)"
        )
        insertModel(model)
        return .model(model)
    }

    // MARK: - Model Lookup

    /// Search available and suggested models for a match (case-insensitive).
    private func findExistingModel(id: String) -> (model: MLXModel?, found: Bool) {
        if let m = availableModels.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) {
            return (m, true)
        }
        if let m = suggestedModels.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) {
            return (m, true)
        }
        return (nil, false)
    }

    /// Insert a model into the catalog and initialize its download state.
    private func insertModel(_ model: MLXModel) {
        availableModels.insert(model, at: 0)
        downloadService.downloadStates[model.id] = model.isDownloaded ? .completed : .notStarted
    }

    // MARK: - Download Forwarding (delegates to ModelDownloadService)

    func downloadModel(withRepoId repoId: String) {
        guard let model = resolveModel(byRepoId: repoId) else { return }
        downloadService.download(model)
    }

    func downloadModel(
        _ model: MLXModel,
        route: ModelDownloadService.DownloadRoute = .direct
    ) {
        downloadService.download(model, route: route)
    }

    /// Downloads `model` from the nearby Mac the user picked it from. Files
    /// are still checked against Hugging Face when it can be reached.
    func downloadModel(_ model: MLXModel, fromNearbyHost source: NearbySource) {
        downloadService.download(model, nearby: source)
    }
    func cancelDownload(_ modelId: String) { downloadService.cancel(modelId) }

    /// Ids of models whose download is running or paused.
    public static var unfinishedDownloadIds: Set<String> {
        Set(
            shared.downloadStates.compactMap { id, state in
                switch state {
                case .downloading, .paused: return id
                default: return nil
                }
            })
    }

    public static func cancelDownloads(_ ids: Set<String>) { ids.forEach(shared.cancelDownload) }
    func pauseDownload(_ modelId: String) { downloadService.pause(modelId) }
    func resumeDownload(_ modelId: String) {
        guard let model = resolveModel(byRepoId: modelId) else { return }
        downloadService.resume(model)
    }
    func deleteModel(_ model: MLXModel) async { await downloadService.delete(model) }

    func estimateDownloadSize(for model: MLXModel) async -> Int64? {
        if model.hasLocalInstallationEvidence, let bytes = model.downloadSizeBytes, bytes > 0 { return bytes }
        return await downloadService.estimateSize(for: model)
    }

    /// Publish a size resolved on demand by the detail sheet back into the
    /// in-memory catalog. `ModelSizeCache` already persists the measurement;
    /// this keeps cards, filters, onboarding, and a reopened sheet from
    /// continuing to render the name-derived fallback until the next launch.
    /// Publish an n-gram (SSD-resident) byte count resolved by the detail sheet, so cards and filters use the
    /// same RAM verdict the sheet shows.
    func applyResolvedSSDResidentBytes(_ bytes: Int64, for modelId: String) {
        guard bytes >= 0 else { return }
        func updating(_ models: [MLXModel]) -> ([MLXModel], Bool) {
            var changed = false
            let updated = models.map { model in
                guard !model.hasLocalInstallationEvidence,
                    model.id.caseInsensitiveCompare(modelId) == .orderedSame, model.ssdResidentBytes != bytes
                else { return model }
                changed = true
                return model.withSSDResidentBytes(bytes)
            }
            return (updated, changed)
        }
        let available = updating(availableModels)
        if available.1 { availableModels = available.0 }
        let suggested = updating(suggestedModels)
        if suggested.1 { suggestedModels = suggested.0 }
    }

    func applyResolvedDownloadSize(_ bytes: Int64, for modelId: String) {
        guard bytes > 0 else { return }

        func updating(_ models: [MLXModel]) -> ([MLXModel], Bool) {
            var changed = false
            let updated = models.map { model in
                guard !model.hasLocalInstallationEvidence,
                    model.id.caseInsensitiveCompare(modelId) == .orderedSame,
                    model.downloadSizeBytes != bytes
                else { return model }
                changed = true
                return model.withDownloadSize(bytes)
                    .withWeightSize(ModelSizeCache.bytes(forId: ModelSSDResidency.weightFilesCacheKey(model.id)))
            }
            return (updated, changed)
        }

        let available = updating(availableModels)
        if available.1 { availableModels = available.0 }

        let suggested = updating(suggestedModels)
        if suggested.1 { suggestedModels = suggested.0 }
    }

    func effectiveDownloadState(for model: MLXModel) -> DownloadState {
        downloadService.effectiveState(for: model)
    }

    func downloadProgress(for modelId: String) -> Double {
        downloadService.progress(for: modelId)
    }

    var downloadStates: [String: DownloadState] { downloadService.downloadStates }
    var downloadMetrics: [String: ModelDownloadService.DownloadMetrics] { downloadService.downloadMetrics }
    var totalDownloadedSize: Int64 { downloadService.totalDownloadedSize }
    var totalDownloadedModelCount: Int { downloadService.totalDownloadedModelCount }
    var totalDownloadedSizeString: String { downloadService.totalDownloadedSizeString }
    var activeDownloadsCount: Int { downloadService.activeDownloadsCount }
    var downloadAlert: ModelDownloadService.DownloadAlertInfo? {
        get { downloadService.downloadAlert }
        set { downloadService.downloadAlert = newValue }
    }

    /// Deduplicated merge of suggestedModels + availableModels: one entry per
    /// lowercased id, preferring curated descriptions.
    ///
    /// Order is deterministic: rows keep the insertion order of `combined`
    /// (suggestedModels first, then availableModels). Earlier this returned
    /// `Dictionary.values`, whose iteration order is unspecified and reshuffles
    /// between calls — so any view that recomputed on a tick (e.g. the
    /// onboarding picker observing `SystemMonitorService`'s 2s timer) saw the
    /// rows jump around. Preserving insertion order keeps the list stable.
    ///
    /// On an id collision the representative is the entry that carries
    /// installation evidence (see `deduplicatedModels(suggested:available:)`).
    func deduplicatedModels() -> [MLXModel] {
        Self.deduplicatedModels(suggested: suggestedModels, available: availableModels)
    }

    /// Pure form of `deduplicatedModels()` so the inventory contract is
    /// testable without a manager and callable off the main actor.
    ///
    /// The first occurrence of an id keeps its slot. When a later occurrence
    /// carries installation evidence (`bundleDirectory` / `rootDirectory` /
    /// `externalSource`) and the one in the slot does not, the slot takes the
    /// first entry's editorial fields merged with the later entry's
    /// installation metadata. Before this, the suggestion always won, so an
    /// externally installed bundle whose id was also a curated or org
    /// suggestion was represented by a card that probed the managed models
    /// directory and reported not-downloaded: the Models page header, the
    /// On Device tab and the Catalog cards undercounted while the sidebar
    /// badge, picker and spawn checks (built from `availableModels`) did not.
    nonisolated static func deduplicatedModels(
        suggested: [MLXModel],
        available: [MLXModel]
    ) -> [MLXModel] {
        var ordered: [MLXModel] = []
        var indexByLowerId: [String: Int] = [:]
        for m in suggested + available {
            let key = m.id.lowercased()
            if let existingIndex = indexByLowerId[key] {
                let existing = ordered[existingIndex]
                if m.hasLocalInstallationEvidence && !existing.hasLocalInstallationEvidence {
                    ordered[existingIndex] = existing.mergingLocalInstallationMetadata(from: m)
                }
            } else {
                indexByLowerId[key] = ordered.count
                ordered.append(m)
            }
        }
        return ordered
    }

    // MARK: - Installed inventory

    /// THE installed-models inventory: every known model (suggested or
    /// available), one entry per id, that is complete on disk. The sidebar
    /// Local Models badge, the Models page header count and size, the On
    /// Device tab, the config catalog/planner/applier/exporter, `osaurus_inspect`
    /// and onboarding all read this, so they cannot disagree with each other.
    ///
    /// `isDownloaded` probes the disk on a cache miss; callers on the main
    /// actor that cannot afford that (the badge store) capture
    /// `deduplicatedModels()` here and run `installedModels(among:)` off main.
    func installedModels() -> [MLXModel] {
        Self.installedModels(among: deduplicatedModels())
    }

    var installedModelCount: Int { installedModels().count }

    /// Waits for the launch-time disk scan and folds it into the inventory,
    /// so `installedModels()` lists every bundle on this Mac and not only the
    /// curated entries seeded at init. For callers that run right after
    /// launch and would otherwise read "scan not landed" as "not installed".
    func awaitInstalledInventory() async {
        await Self.awaitLocalModelsCacheReadyForDispatch()
        let localModels = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                // Materialize the external registry too; discovery only reads
                // its non-blocking snapshot, which is empty until built.
                _ = ExternalModelLocator.models()
                continuation.resume(returning: Self.discoverLocalModels())
            }
        }
        mergeAvailable(with: localModels, refreshLocalInstallationMetadata: true)
    }

    /// `!installedModels().isEmpty`, stopping at the first installed entry
    /// instead of probing every candidate.
    var hasInstalledModels: Bool { deduplicatedModels().contains(where: Self.isInstalledInventoryModel) }

    /// The installed subset of an inventory candidate list (the output of
    /// `deduplicatedModels()`), computed wherever the caller is. Pure over
    /// its input so a background task can run it on a main-actor snapshot.
    nonisolated static func installedModels(among candidates: [MLXModel]) -> [MLXModel] {
        // INVARIANT: UI, configuration and setup checks share this installed
        // subset; catalog refresh preserves local evidence. Guarded by
        // InstalledModelInventoryTests (landing orders and surface counts).
        candidates.filter(isInstalledInventoryModel)
    }

    /// Complete on disk and able to chat. Embedding bundles (e.g. potion
    /// imported from the HF cache) are excluded: Osaurus ships its own
    /// embedder, and they can't serve chat completions.
    nonisolated private static func isInstalledInventoryModel(_ model: MLXModel) -> Bool {
        model.isDownloaded && !model.isEmbedding
    }

    // MARK: - Private Methods

    /// Heuristic for non-allowlisted orgs: the repo id should advertise MLX/vMLX
    /// compatibility in its name. Do not require the literal token `MLX` only:
    /// JANG/JANGTQ/MXFP/TurboQuant uploads are MLX-native artifact families and
    /// should reach the Hugging Face metadata check instead of being rejected by
    /// title text alone.
    nonisolated static func nameLooksLikeMLX(_ repoId: String) -> Bool {
        let lower = repoId.lowercased()
        return lower.contains("-mlx") || lower.contains("_mlx") || lower.hasSuffix("/mlx")
            || lower.contains("mlx-")
            || lower.contains("-mxfp") || lower.contains("_mxfp")
            || lower.contains("-jang") || lower.contains("_jang")
            || lower.contains("-jangtq") || lower.contains("_jangtq")
            || lower.contains("turboquant")
    }

    static func sdkSupportedModelIds() -> Set<String> {
        var allowed: Set<String> = []
        for config in LLMRegistry.shared.models {
            allowed.insert(config.name.lowercased())
        }
        return allowed
    }

    static func registryModels() -> [MLXModel] {
        return LLMRegistry.shared.models.map { cfg in
            let id = cfg.name
            return MLXModel(
                id: id,
                name: ModelMetadataParser.friendlyName(from: id),
                description: L("From MLX registry"),
                downloadURL: "https://huggingface.co/\(id)"
            )
        }
    }
}

// MARK: - Dynamic model discovery (Hugging Face)

extension ModelManager {
    /// Parses a "yyyy-MM-dd" string into a UTC `Date`.
    /// Used to keep the curated date literals readable. Falls back to the epoch
    /// on parse failure so the sort order stays deterministic.
    nonisolated fileprivate static func date(_ ymd: String) -> Date {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .iso8601)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: ymd) ?? Date(timeIntervalSince1970: 0)
    }

    /// Builds a curated `MLXModel` from a single HF repo id. The id is the
    /// canonical source for `name` (via `friendlyName`) and `downloadURL`,
    /// so all three can never drift out of sync — the duplication that
    /// previously hid the `Nemotron-3-Nano-Omni-30B-A3B-JANGTQ` slug typo
    /// is no longer possible.
    nonisolated fileprivate static func curated(
        id: String,
        description: String,
        isTopSuggestion: Bool = false,
        bootstrapDownloadSizeBytes: Int64? = nil,
        modelType: String? = nil,
        releasedAt: Date? = nil,
        useCase: ModelUseCase? = nil
    ) -> MLXModel {
        MLXModel(
            id: id,
            name: ModelMetadataParser.friendlyName(from: id),
            description: description,
            downloadURL: "https://huggingface.co/\(id)",
            isTopSuggestion: isTopSuggestion,
            downloadSizeBytes: bootstrapDownloadSizeBytes,
            modelType: modelType,
            releasedAt: releasedAt,
            useCase: useCase
        )
    }

    /// Fully curated models with descriptions we control.
    /// Order is a fallback only — `LanguageModelCatalog.makeLists` sorts by
    /// top-pick → `releasedAt` desc → name.
    nonisolated fileprivate static let curatedSuggestedModels: [MLXModel] = [
        // Recommendations (2026-11-11). Onboarding offers only
        // `ConfigureAIState.preferredOnboardingModelId` (Raptor 0.7), on every
        // Mac. `isTopSuggestion` drives the Models tab "Top Picks" section and
        // the full-DMG bundled-brain gate; it no longer feeds a per-RAM
        // onboarding pick. Top Picks: Raptor 0.7 4B, LFM3-VL 2B, Diplodocus
        // preview, Qwen3.8 27B, MiniCPM-V 4.7 35B-A3B and Flint 40B-A2.5B
        // (JANG_4M + JANG_6M, grouped into one family row). JANG builds have
        // no name-derived size, so each Top Pick bootstraps its measured Hub
        // size for the fit label until `ModelSizeCache` refreshes.
        // Gemma 4, Ornith 1.5, Nanbeige 4.2, Qwen 3.6, Nemotron-3 and Bonsai
        // stay installable from the catalog but are not Top Picks.

        // MARK: Gemma 4 — multimodal

        curated(
            id: "OsaurusAI/gemma-4-12B-it-MXFP8",
            description:
                "Gemma 4 12B multimodal — images, video, and audio at high-precision MXFP8. 128K context.",
            modelType: "gemma4",
            releasedAt: date("2026-06-01"),
            useCase: .vision
        ),

        curated(
            id: "OsaurusAI/gemma-4-E2B-it-qat-MXFP4",
            description:
                "Gemma 4 E2B QAT — quantization-aware 4-bit. Smallest multimodal floor. Catalog build; not an onboarding recommendation (QAT/MXFP4 excluded). 128K context.",
            modelType: "gemma4",
            releasedAt: date("2026-06-09"),
            useCase: .smallest
        ),

        curated(
            id: "OsaurusAI/gemma-4-E4B-it-qat-MXFP4",
            description:
                "Gemma 4 E4B QAT — quantization-aware 4-bit multimodal edge model. Catalog build; not an onboarding recommendation (QAT/MXFP4 excluded). 128K context.",
            modelType: "gemma4",
            releasedAt: date("2026-06-09"),
            useCase: .vision
        ),

        curated(
            id: "OsaurusAI/gemma-4-12B-it-qat-MXFP4",
            description:
                "Gemma 4 12B dense QAT — quantization-aware 4-bit. Catalog build; not an onboarding recommendation (QAT/MXFP4 excluded — prefer the 12B-it-MXFP8 build). 128K context.",
            modelType: "gemma4",
            releasedAt: date("2026-06-09"),
            useCase: .vision
        ),

        curated(
            id: "OsaurusAI/gemma-4-31B-it-qat-MXFP4",
            description:
                "Gemma 4 31B dense QAT — quantization-aware 4-bit. Catalog build; not an onboarding recommendation (QAT/MXFP4 excluded). 128K context.",
            modelType: "gemma4",
            releasedAt: date("2026-06-09"),
            useCase: .vision
        ),

        curated(
            id: "OsaurusAI/gemma-4-26B-A4B-it-qat-MXFP4",
            description:
                "Gemma 4 26B-A4B QAT — quantization-aware 4-bit MoE (~4B active) vision model. Catalog build; not an onboarding recommendation (QAT/MXFP4 excluded). 128K context.",
            modelType: "gemma4",
            releasedAt: date("2026-06-09"),
            useCase: .vision
        ),

        // Lower-precision Gemma 4 edge fallbacks (NOT defaults). Within the
        // E-series, 8-bit retains far better than 4-bit (E4B: 17% vs 33%
        // bounce; E2B: median 19 vs 2 messages). The 4-bit builds stay listed
        // only as the smallest-download option for the most RAM-constrained
        // Macs; prefer the 8-bit builds (below).
        curated(
            id: "OsaurusAI/gemma-4-E4B-it-4bit",
            description:
                "Smallest-download E4B build — lower-precision 4-bit fallback. Prefer the 8-bit or QAT E4B for better first-run quality.",
            modelType: "gemma4",
            releasedAt: date("2026-04-06"),
            useCase: .vision
        ),

        curated(
            id: "OsaurusAI/gemma-4-E2B-it-4bit",
            description:
                "Smallest-download Gemma 4 build — lowest-precision 4-bit fallback. Runs on any Mac.",
            modelType: "gemma4",
            releasedAt: date("2026-04-06"),
            useCase: .smallest
        ),

        // MARK: Qwen 3.6
        //
        // Qwen 3.6 keeps the `qwen3_5_moe` / `qwen3_5` model_type identifier,
        // so vmlx-swift's existing Qwen35Model / Qwen35MoEModel classes
        // handle it. JANGTQ variants use the same model_type but are routed
        // to Qwen35JANGTQModel at load time based on jang_config.weight_format
        // (`"mxtq"`) — no osaurus-side branching required.

        curated(
            id: "OsaurusAI/Qwen3.6-35B-A3B-MXFP8-MTP",
            description:
                "Qwen 3.6 35B MoE (~3B active) vision model. MXFP8 + multi-token-prediction speculative decode — the precision-first sibling of the MXFP4 build. 256K context.",
            modelType: "qwen3_5_moe",
            releasedAt: date("2026-05-20"),
            useCase: .vision
        ),

        // Lower-precision MoE sibling — kept in the catalog, demoted from Top
        // Pick in favour of the MXFP8-MTP build above (precision-first; avoids
        // two near-identical Qwen 3.6 35B top picks).
        curated(
            id: "OsaurusAI/Qwen3.6-35B-A3B-mxfp4",
            description:
                "Qwen 3.6 35B MoE vision model. MXFP4 quantization — best quality per byte. 256K context.",
            modelType: "qwen3_5_moe",
            releasedAt: date("2026-04-16"),
            useCase: .vision
        ),

        // MARK: Raptor 0.7 (Spark-X2.6 — the only onboarding model)
        //
        // Bootstrap size is the Hub download set at the commit
        // `fetch_bundled_model.sh` pins, so the onboarding card shows a size
        // and fit label before the Hub size fetch returns.

        curated(
            id: "OsaurusAI/Raptor-0.7-4B-JANG_6M",
            description:
                "Raptor 0.7 4B, the local agent model for Osaurus, on Spark-X2.6. JANG_6M — files, workbooks, sandbox, delegation and workflows in a 3.41 GiB dense bundle. 1M context.",
            isTopSuggestion: true,
            bootstrapDownloadSizeBytes: 3_677_782_859,
            modelType: "spark2_5",
            releasedAt: date("2026-11-12"),
            useCase: .general
        ),

        // Raptor v0.5 8B-A1B and Raptor 0.6 4B were retired from the catalog
        // as their successors shipped — see `retiredOsaurusOrgIds`. Installed
        // copies still load from the local scan.

        // MARK: LFM3-VL (Liquid AI vision-language — Top Pick)

        curated(
            id: "OsaurusAI/LFM3-VL-2B-JANG_6M",
            description:
                "Liquid AI LFM3-VL 2B vision-language model — images and video in a ~2 GB download. JANG_6M. 128K context.",
            isTopSuggestion: true,
            bootstrapDownloadSizeBytes: 2_059_332_288,
            modelType: "lfm3_vl",
            releasedAt: date("2026-10-28"),
            useCase: .vision
        ),

        // MARK: Diplodocus (K2 Horizon — Top Pick)

        curated(
            id: "OsaurusAI/Diplodocus-preview-JANG_6M",
            description:
                "Diplodocus preview, a reasoning and tool-use model for documents, spreadsheets and finance on the K2 Horizon architecture. JANG_6M. 512K context.",
            isTopSuggestion: true,
            bootstrapDownloadSizeBytes: 6_959_436_049,
            modelType: "k2_horizon",
            releasedAt: date("2026-10-14"),
            useCase: .general
        ),

        // MARK: Qwen 3.8 (dense vision — Top Pick)

        curated(
            id: "OsaurusAI/Qwen3.8-27B-JANG_4D",
            description:
                "Qwen 3.8 27B dense vision model with thinking and tool use — images and video. JANG_4D. 256K context.",
            isTopSuggestion: true,
            bootstrapDownloadSizeBytes: 26_551_442_542,
            modelType: "qwen3_5",
            releasedAt: date("2026-10-07"),
            useCase: .vision
        ),

        // MARK: MiniCPM-V 4.7 (vision MoE — Top Pick)

        curated(
            id: "OsaurusAI/MiniCPM-V-4.7-35B-A3B-JANG_4M",
            description:
                "MiniCPM-V 4.7 35B-A3B vision MoE (~3B active) with thinking — images and video. JANG_4M. 256K context.",
            isTopSuggestion: true,
            bootstrapDownloadSizeBytes: 24_698_006_436,
            modelType: "minicpmv4_7",
            releasedAt: date("2026-10-13"),
            useCase: .vision
        ),

        // MARK: Flint (coding-agent MoE — Top Pick)
        //
        // Both quantizations are Top Picks; the Models tab groups them into
        // one family row with a Versions picker.

        curated(
            id: "OsaurusAI/Flint-40B-A2.5B-JANG_4M",
            description:
                "Flint 40B-A2.5B coding-agent MoE (~2.5B active) for Osaurus — reasoning and tool use. JANG_4M, the smaller build. 256K context.",
            isTopSuggestion: true,
            bootstrapDownloadSizeBytes: 23_381_798_582,
            modelType: "flint",
            releasedAt: date("2026-10-22"),
            useCase: .coding
        ),

        curated(
            id: "OsaurusAI/Flint-40B-A2.5B-JANG_6M",
            description:
                "Flint 40B-A2.5B coding-agent MoE (~2.5B active) for Osaurus — reasoning and tool use. JANG_6M, the higher-precision build. 256K context.",
            isTopSuggestion: true,
            bootstrapDownloadSizeBytes: 32_844_164_206,
            modelType: "flint",
            releasedAt: date("2026-10-22"),
            useCase: .coding
        ),

        // MARK: Ornith 1.5 (Qwen 3.5 hybrid backbone)
        //
        // Successor to the 1.0 MXFP8 Top Picks. Those Hub repos
        // (`Ornith-1.0-9B-MXFP8` / `Ornith-1.0-35B-MXFP8`) were removed, so
        // onboarding downloads of the old IDs died at the file-list fetch
        // ("Could not retrieve file list from Hugging Face"). 1.5 keeps the
        // same `qwen3_5` / `qwen3_5_moe` runtime classes (Gated-DeltaNet
        // linear attention + full attention). MXFP8 is the curated
        // representative per family (precision-first); JANG siblings stay
        // auto-fetched and collapse into each family card's Versions picker.

        curated(
            id: "OsaurusAI/Ornith-1.5-9B-MXFP8",
            description:
                "Ornith 1.5 9B vision-language model, tuned for agentic coding on a Qwen 3.5 hybrid backbone. MXFP8 — near-lossless precision. 256K context.",
            modelType: "qwen3_5",
            releasedAt: date("2026-08-19"),
            useCase: .vision
        ),

        curated(
            id: "OsaurusAI/Ornith-1.5-35B-A3B-MXFP8",
            description:
                "Ornith 1.5 35B-A3B vision-language MoE, state-of-the-art open agentic coding for its size. MXFP8 — near-lossless precision. 256K context.",
            modelType: "qwen3_5_moe",
            releasedAt: date("2026-08-19"),
            useCase: .vision
        ),

        // MARK: Nanbeige 4.3 (looped transformer)
        //
        // 22 physical layers × 2 loops (44 KV slots), text-only, 512K context,
        // hybrid thinking on/off (`preserve_thinking` default true), native XML
        // and JSON tool calls. Group-size 32 affine JANG with BF16 scales/norms;
        // bootstrap exact Hub weight shard sizes so fit labels reflect the real
        // 3.84 GiB / 4.37 GiB working set rather than a 3B name heuristic.

        curated(
            id: "OsaurusAI/Nanbeige4.3-3B-JANG_6M",
            description:
                "Nanbeige 4.3 3B looped-transformer coding, tool-use, and reasoning model (en + zh). 6-bit/8-bit affine JANG (3.84 GiB) — 97.7% trace top-1. 512K context.",
            bootstrapDownloadSizeBytes: 4_118_000_000,
            modelType: "nanbeige",
            releasedAt: date("2026-12-10"),
            useCase: .coding
        ),

        curated(
            id: "OsaurusAI/Nanbeige4.3-3B-JANG_8M",
            description:
                "Nanbeige 4.3 3B looped-transformer coding, tool-use, and reasoning model (en + zh). Near-lossless 8-bit affine JANG (4.37 GiB) — 98.2% trace top-1. 512K context.",
            bootstrapDownloadSizeBytes: 4_692_000_000,
            modelType: "nanbeige",
            releasedAt: date("2026-12-10"),
            useCase: .coding
        ),

        // MARK: Nanbeige 4.2 (looped transformer)
        //
        // 22 physical layers × 2 loops (44 KV slots), text-only, 256K, tools
        // + thinking. The MXFP8 sibling is format coverage and loses on
        // fidelity *and* size to both JANG profiles (live card: Tokyo-capital
        // miss on MXFP8; JANG_6M is 5/5 top-1, KL 0.001), so JANG_6M is the
        // curated build. Hub weight shard is ~3.9 GB; bootstrap that
        // measurement so the fit label isn't the 0.5 byte/param JANG
        // fallback (~1.5 GB), which would look comfortable on an 8 GB Mac
        // when the real working set is ~4.5 GB.

        curated(
            id: "OsaurusAI/Nanbeige4.2-3B-JANG_6M",
            description:
                "Nanbeige 4.2 3B looped-transformer reasoning model (en + zh). 6-bit affine JANG — the quality pick of the family. 256K context.",
            bootstrapDownloadSizeBytes: 3_921_000_000,
            modelType: "nanbeige",
            releasedAt: date("2026-07-28"),
            useCase: .general
        ),

        // MARK: Bonsai (prism-ml, Qwen 3.5 dense backbone)
        //
        // Extreme low-bit dense 27B vision-language models converted from
        // prism-ml's Bonsai checkpoints. Text matrices use affine JANG
        // (schema-2 discrete storage — not JANGTQ/MXTQ or a codebook
        // sidecar); vision components stay 4-bit affine. Same `qwen3_5`
        // runtime class as Qwen 3.6 / Ornith dense builds. Demoted from Top
        // Picks (2026-08-26): user feedback showed the dense 27B — every
        // parameter active per token, unlike an MoE — decodes far too slowly
        // for a recommended default, so both variants are catalog-only now.
        // Their mixed text/vision precision cannot be estimated accurately
        // from `27B × bit-width`, so the current Hub sizes bootstrap
        // first-launch hardware selection until `ModelSizeCache` refreshes.

        curated(
            id: "OsaurusAI/Bonsai-27b-Ternary-JANG",
            description:
                "Bonsai 27B dense vision model on a Qwen 3.5 backbone. Ternary (2-bit slot) affine JANG text weights — ~8 GB on disk.",
            bootstrapDownloadSizeBytes: 8_040_700_199,
            modelType: "qwen3_5",
            releasedAt: date("2026-07-14"),
            useCase: .vision
        ),

        curated(
            id: "OsaurusAI/Bonsai-27b-1bit-JANG",
            description:
                "Bonsai 27B dense vision model on a Qwen 3.5 backbone. 1-bit affine JANG text weights — smallest of the family at ~4.7 GB.",
            bootstrapDownloadSizeBytes: 4_679_030_015,
            modelType: "qwen3_5",
            releasedAt: date("2026-07-14"),
            useCase: .vision
        ),

        // MARK: MiniMax M2.7 (JANGTQ MoE)
        //
        // 228.7B total / ~1.4B active MoE (256 experts, top-8) with 192K context.
        // Always-reasoning chat template. Auto-routed to MiniMaxJANGTQModel via
        // jang_config.json (`weight_format: mxtq`) at load time — no osaurus-side
        // branching required.

        curated(
            id: "OsaurusAI/MiniMax-M2.7-JANGTQ4",
            description:
                "MiniMax M2.7 228B agentic MoE, 4-bit TurboQuant routed experts. Near-bf16 quality at ~25% of bf16 disk. 192K context.",
            modelType: "minimax_m2",
            releasedAt: date("2026-04-17"),
            useCase: .general
        ),

        curated(
            id: "OsaurusAI/MiniMax-M2.7-JANGTQ",
            description:
                "MiniMax M2.7 228B agentic MoE, 2-bit TurboQuant routed experts. Smallest footprint of the family. 192K context.",
            modelType: "minimax_m2",
            releasedAt: date("2026-04-17"),
            useCase: .general
        ),

        curated(
            id: "OsaurusAI/MiniMax-M2.7-Small-JANGTQ",
            description:
                "MiniMax M2.7 Small agentic MoE, TurboQuant routed experts — the most-liked OsaurusAI model. 192K context.",
            modelType: "minimax_m2",
            releasedAt: date("2026-06-05"),
            useCase: .general
        ),

        // MARK: Nemotron-3 Nano Omni Reasoning (hybrid Mamba-2 SSM + Attn + MoE)
        //
        // 30B total / ~3B active. 52-layer hybrid: 23 Mamba-2 SSM layers,
        // 23 MoE layers (128 routed × 6 active + 1 shared, ReLU² activation),
        // 6 attention layers (GQA 32q × 2kv, NO RoPE — position info from
        // Mamba). 262K native context. Reasoning ON by default — chat
        // template emits `<think>...</think>` segments parsed by vmlx's
        // think_xml stamp (auto-resolved from `model_type=nemotron_h`).
        //
        // Tool format: `nemotron` (NeMo-style) — auto-resolved by vmlx via
        // jang_config.capabilities or model-type heuristic.
        // Cache: hybrid — `MambaCache(size=2)` for the 23 M layers,
        // `KVCacheSimple` for the 6 * layers, nil for E layers. vmlx's
        // `CacheCoordinator.isHybrid` auto-flips on first slot admission
        // via `BatchEngine.admitPendingRequests`; osaurus *also* calls
        // `setHybrid(true)` eagerly in `ModelRuntime.installCacheCoordinator`
        // for any name matching `isKnownHybridModel(name:)` — Nemotron-3
        // matches via the `nemotron-3` substring. The eager set is harmless
        // (per OMNI-OSAURUS-HOOKUP.md §5.1) and avoids a one-frame stale-flag
        // window if a request lands via the single-slot Evaluate path before
        // BatchEngine has flipped the flag.
        // Sampling recipe per `research/NEMOTRON-OMNI-RUNTIME-2026-04-28.md`:
        // T=0.6 top_p=0.95 (DeepSeek-style). Bundles ship those defaults
        // in `generation_config.json`; `LocalGenerationDefaults` reads them.

        curated(
            id: "OsaurusAI/Nemotron-3-Nano-Omni-30B-A3B-MXFP4",
            description:
                "NVIDIA Nemotron-3 30B Reasoning hybrid (Mamba-2 + MoE). MXFP4 quantization — fastest decode path. 262K context.",
            modelType: "nemotron_h",
            releasedAt: date("2026-04-28"),
            useCase: .reasoning
        ),

        // MARK: ZAYA1 (CCA hybrid attention — reasoning + tool use)
        //
        // 8B reasoning + tool-use model with CCA hybrid attention. Kept as
        // catalog (non-Top-Pick) pending the ZAYA CCA companion-cache +
        // pooling proof required by the runtime non-negotiables; promote to a
        // Top Pick (it's small) only after that proof lands. `modelType` is
        // left to runtime auto-detection from config.json — no pre-download
        // hint is hardcoded for a family whose `model_type` isn't confirmed.

        curated(
            id: "OsaurusAI/ZAYA1-8B-MXFP4",
            description:
                "ZAYA1 8B reasoning + tool-use model with CCA hybrid attention. MXFP4 quantization.",
            releasedAt: date("2026-06-05"),
            useCase: .reasoning
        ),

        // MARK: Laguna-XS.2 (preview — vmlx engine support pending)
        //
        // Poolside's `model_type=laguna` — agentic-coding 33B/3B-active MoE,
        // 40 layers, hybrid SWA + full attention with per-layer head counts,
        // dual RoPE (full=YaRN, swa=default), 256 routed experts top-8 + 1
        // shared expert, sigmoid routing with per-head gating, q_norm/k_norm
        // in attention. Text-only. 131K context.
        //
        // The hybrid here is SLIDING-WINDOW + full attention (handled by
        // `RotatingKVCache` + `KVCacheSimple` per-layer in vmlx), NOT the
        // Mamba/Attn/MoE pattern used by Nemotron-3. So `isKnownHybridModel`
        // intentionally does NOT match Laguna — `setHybrid(true)` is for
        // SSM-state companion caches, which Laguna doesn't have.
        //
        // The chat template (`laguna_glm_thinking_v5/chat_template.jinja`)
        // ships an `enable_thinking` Jinja kwarg that defaults to false;
        // the per-model `LagunaThinkingProfile` in `ModelOptions.swift`
        // exposes a "Disable Thinking" toggle so reasoning can be flipped
        // on per request.
        //
        // Quant + bundle metadata per `jang_tools/convert_laguna_jangtq.py`
        // and `jang_tools/convert_laguna_mxfp4.py`. `jang_config.json` v2:
        //   { "weight_format": "mxtq" | "mxfp4",
        //     "source_model.architecture": "laguna",
        //     "has_vision/audio/video": false,
        //     "mxtq_bits": { attention=8, shared_expert=8,
        //                    routed_expert=2|4, embed_lm_head=8 } }
        // The shared `validateJANGTQSidecarIfRequired` preflight catches
        // mislabeled bundles (sidecar present but `weight_format != "mxtq"`)
        // for any JANGTQ family — Laguna inherits that protection.

        curated(
            id: "OsaurusAI/Laguna-XS.2-mxfp4",
            description:
                "Poolside Laguna-XS.2 33B/3B-active agentic-coding MoE. MXFP4 quant — fastest decode. 131K context, 256 experts top-8.",
            modelType: "laguna",
            releasedAt: date("2026-04-30"),
            useCase: .coding
        ),

        curated(
            id: "OsaurusAI/Laguna-XS.2-JANGTQ",
            description:
                "Poolside Laguna-XS.2 33B/3B-active agentic-coding MoE, 2-bit TurboQuant routed experts. Smallest footprint (~10 GB). 131K context.",
            modelType: "laguna",
            releasedAt: date("2026-04-30"),
            useCase: .coding
        ),

        // MARK: gemma-4-12B (lower-precision companion)

        curated(
            id: "OsaurusAI/gemma-4-12B-it-MXFP4",
            description:
                "Gemma 4 12B multimodal at MXFP4 — smaller, lower-precision companion to the 12B MXFP8 build. 128K context.",
            modelType: "gemma4",
            releasedAt: date("2026-06-01"),
            useCase: .vision
        ),

        // MARK: Large / specialist catalog
        //
        // Not Top Picks. Each is gated on real Osaurus load +
        // decode + architecture-correct cache proof before any Top-Pick
        // promotion. `modelType` hints below are inferred from HF tags and are
        // confirmed/overridden by runtime auto-detection from each repo's
        // config.json at load time.

        curated(
            id: "OsaurusAI/Step-3.7-Flash-JANG_K",
            description:
                "Step 3.7 Flash vision-language model, JANG K-quant. Specialist.",
            modelType: "step3p7",
            releasedAt: date("2026-06-05"),
            useCase: .vision
        ),

        curated(
            id: "OsaurusAI/Holo3-35B-A3B-mxfp4",
            description:
                "Holo3 35B-A3B computer-use GUI agent. MXFP4 vision MoE. Specialist.",
            modelType: "qwen3_5_moe",
            releasedAt: date("2026-06-05"),
            useCase: .coding
        ),

        curated(
            id: "OsaurusAI/Holo3-35B-A3B-JANGTQ4",
            description:
                "Holo3 35B-A3B computer-use GUI agent, 4-bit TurboQuant. Vision MoE. Specialist.",
            modelType: "qwen3_5_moe",
            releasedAt: date("2026-06-05"),
            useCase: .coding
        ),

        // MARK: Gemma 4 E-series — 8-bit retention builds
        //
        // Within the E-series, 8-bit retains far better than 4-bit, so these
        // are the high-precision edge builds (not the 4-bit fallbacks above).
        // `releasedAt` is mid-2026 so newest-first lists sort them above the
        // April 4-bit builds.

        curated(
            id: "OsaurusAI/gemma-4-E4B-it-8bit",
            description:
                "Gemma 4 E4B multimodal edge model — 8-bit precision, the highest-retention E4B build. Images, video, audio. 128K context.",
            modelType: "gemma4",
            releasedAt: date("2026-06-02"),
            useCase: .vision
        ),

        curated(
            id: "OsaurusAI/gemma-4-E2B-it-8bit",
            description:
                "Smallest high-precision multimodal model — 8-bit, the best quality that still runs on any Mac. 128K context.",
            modelType: "gemma4",
            releasedAt: date("2026-06-02"),
            useCase: .smallest
        ),

        // MARK: LFM2.5 (Liquid AI hybrid MoE — catalog only, listed last)
        //
        // Kept at the tail of the catalog so LFM2.5 rows render at the bottom
        // of order-following lists. Installable from the catalog; not a Top
        // Pick.

        curated(
            id: "OsaurusAI/LFM2.5-8B-A1B-MXFP8",
            description:
                "Liquid AI LFM2.5 8B hybrid MoE (~1B active), MXFP8 — high-precision, fast Apple Silicon chat. 128K context.",
            modelType: "lfm2_moe",
            releasedAt: date("2026-05-29"),
            useCase: .general
        ),
    ]

    /// Lowercased IDs of curated entries. Used by the Recommended-tab sort to
    /// pin curated models above auto-fetched org listings.
    nonisolated static let curatedSuggestedIds: Set<String> = Set(
        curatedSuggestedModels.map { $0.id.lowercased() }
    )

    /// OsaurusAI org repos intentionally retired from the catalog (superseded
    /// / lower-precision dupes). The org auto-fetch would otherwise re-surface
    /// them as plain non-curated rows, defeating the removal — so the merge in
    /// `applyOsaurusOrgFetch` drops any auto-fetched entry whose id is in this
    /// set. Lowercased for matching.
    nonisolated static let retiredOsaurusOrgIds: Set<String> = Set([
        "osaurusai/qwen3.5-122b-a10b-jang_4k",
        "osaurusai/qwen3.5-122b-a10b-jang_2s",
        "osaurusai/qwen3.5-35b-a3b-jang_4k",
        "osaurusai/qwen3.5-35b-a3b-jang_2s",
        "osaurusai/gemma-4-31b-it-jang_4m",
        "osaurusai/gemma-4-26b-a4b-it-4bit",
        "osaurusai/gemma-4-26b-a4b-it-jang_2l",
        "osaurusai/gemma-4-26b-a4b-it-jang_4m",
        "osaurusai/gemma-4-26b-a4b-it-mxfp4",
        "osaurusai/diffusiongemma-26b-a4b-it-mxfp8",
        // Ornith 1.0 MXFP8 Top Picks were removed from the Hub (404 on
        // `/tree/main`); 1.5 MXFP8 is the replacement. Keep them retired so
        // a re-upload or stale org listing cannot re-surface a dead download.
        "osaurusai/ornith-1.0-9b-mxfp8",
        "osaurusai/ornith-1.0-35b-mxfp8",
    ]).union(retiredRaptorIds)

    /// Raptor versions earlier builds (Classic) offered, superseded by
    /// Raptor 0.7. Hidden from the catalog; installed copies still load from
    /// the local scan, and `RaptorUpgrade` moves agents on them to 0.7.
    /// Lowercased for matching.
    nonisolated static let retiredRaptorIds: Set<String> = [
        // Raptor v0.5 8B-A1B is superseded by Raptor 0.6 4B (smaller, faster,
        // better quality).
        "osaurusai/raptor-v0.5-8b-a1b-jang_6m",
        // Raptor 0.6 4B is superseded by Raptor 0.7 4B, the onboarding model
        // and the one bundled in the full DMG.
        "osaurusai/raptor-0.6-4b-jang_6m",
        "osaurusai/raptor-0.6-4b-jang_4m",
    ]

    /// HF `pipeline_tag` values that mark a repo as chat-capable (text or
    /// multimodal generation). The org auto-fetch only admits repos whose
    /// pipeline tag is in this set — guards (`token-classification`),
    /// embeddings (`feature-extraction`/`sentence-similarity`), image
    /// pipelines, and speech repos all belong to other Settings panels and
    /// must not surface as chat cards in the Models catalog.
    nonisolated static let chatCapablePipelineTags: Set<String> = [
        "text-generation",
        "text2text-generation",
        "image-text-to-text",
        "audio-text-to-text",
        "video-text-to-text",
        "any-to-any",
    ]

    /// OsaurusAI org repos owned by other Settings panels (Privacy, Voice,
    /// Memory, Images) that must never appear as chat cards, even when the
    /// repo has no `pipeline_tag` on HF. Belt-and-braces alongside the
    /// pipeline-tag gate; lowercased for matching.
    nonisolated static var panelOwnedOrgIds: Set<String> {
        [
            RampartModelManager.repoId.lowercased(),
            AIguardModelManager.repoId.lowercased(),
        ]
    }

    /// True when TREX text execution is linked and registered AND the active
    /// global runtime choice is `.trex` (or `OSAURUS_ENGINE=trex`). Keeps
    /// vMLX-only default filtering intact while admitting GGUF repos when the
    /// user explicitly runs on TREX.
    nonisolated static var allowsGGUFCatalogRepos: Bool {
        guard LocalRuntimeBackends.isTrexTextAvailable else { return false }
        if let env = LocalRuntimeBackendPolicy.parseEnvironmentOverride(
            ProcessInfo.processInfo.environment[LocalRuntimeBackendPolicy.envVarName]
        ) {
            return env == .trex
        }
        return LocalRuntimeBackendStore.shared.settings().defaultChoice == .trex
    }

    /// GGUF repos are excluded on vMLX-only configurations, and admitted when
    /// TREX text execution is available and selected globally.
    nonisolated static func isGGUFRepo(id: String, tags: [String]? = nil) -> Bool {
        if id.lowercased().contains("gguf") { return true }
        return tags?.contains { $0.lowercased() == "gguf" } ?? false
    }

    /// True when an OsaurusAI org repo may appear in the LLM catalog.
    /// Untagged repos pass (MLX conversions frequently omit `pipeline_tag`,
    /// so `nil` is not evidence of a non-chat repo) unless they are owned by
    /// another Settings panel.
    nonisolated static func isChatCatalogEligible(id: String, pipelineTag: String?, tags: [String]? = nil) -> Bool {
        if panelOwnedOrgIds.contains(id.lowercased()) { return false }
        if isGGUFRepo(id: id, tags: tags), !allowsGGUFCatalogRepos { return false }
        guard let tag = pipelineTag?.lowercased(), !tag.isEmpty else { return true }
        return chatCapablePipelineTags.contains(tag)
    }

    /// Decision bundles are downloadable local models, but never chat models.
    /// Require the publisher's task declaration and decision artifacts rather
    /// than inferring the task from a repo name or its chat-capable backbone.
    nonisolated static func isDecisionCatalogEligible(
        id: String, pipelineTag: String?, tags: [String]?, files: [String]?
    ) -> Bool {
        guard !panelOwnedOrgIds.contains(id.lowercased()), !isGGUFRepo(id: id, tags: tags),
            pipelineTag?.lowercased() == "zero-shot-classification",
            tags?.contains(where: { $0.lowercased() == "decision-model" }) == true,
            let files
        else { return false }
        return Set(["jang_config.json", "decision/decision_config.json", "decision/readout.safetensors"])
            .isSubset(of: Set(files))
    }
}

// MARK: - Installed models helpers for services

extension ModelManager {
    /// List installed MLX model names (repo component, lowercased), unique and sorted by name.
    nonisolated static func installedModelNames() -> [String] {
        let models = discoverLocalModels()
        var seen: Set<String> = []
        var names: [String] = []
        for m in models where !m.isDecision && !m.isEmbedding {
            let repo = m.id.split(separator: "/").last.map(String.init)?.lowercased() ?? m.id.lowercased()
            if !seen.contains(repo) {
                seen.insert(repo)
                names.append(repo)
            }
        }
        return names.sorted()
    }

    /// Find an installed model by user-provided name.
    /// Accepts repo name (case-insensitive) or full id (case-insensitive).
    nonisolated static func findInstalledMLXModel(named name: String) -> MLXModel? {
        matchInstalledMLXModel(named: name, in: discoverLocalModels())
    }

    /// Non-blocking variant of `findInstalledMLXModel(named:)` backed by
    /// `localModelsSnapshotNonBlocking()`. View bodies and per-render getters
    /// must use this: with a cold cache `discoverLocalModels()` parks on the
    /// scan condition (up to ~10s) and beachballs the main thread.
    nonisolated static func findInstalledMLXModelFromCache(named name: String) -> MLXModel? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }

        // This runs from view bodies on every 2s memory tick (RAM-feasibility
        // refresh). Rebuilding the merged model list and re-splitting every id
        // per call is wasted main-thread work — and under memory pressure it
        // shows up in hang reports. Memoize per name, invalidated when either
        // the local scan cache or the external catalog changes. Registry
        // identity alone misses completion of the asynchronous catalog build
        // and can retain a provisional miss for the lifetime of the app.
        localModelsCacheCondition.lock()
        let localGen = localModelsCacheGen
        localModelsCacheCondition.unlock()
        let externalGen = ExternalModelLocator.catalogGeneration()

        matchMemoLock.lock()
        if matchMemoLocalGen == localGen, matchMemoExternalGen == externalGen,
            let hit = matchMemo[key]
        {
            matchMemoLock.unlock()
            return hit
        }
        matchMemoLock.unlock()

        let result = matchInstalledMLXModel(named: name, in: localModelsSnapshotNonBlocking())

        matchMemoLock.lock()
        if matchMemoLocalGen != localGen || matchMemoExternalGen != externalGen {
            matchMemo.removeAll(keepingCapacity: true)
            matchMemoLocalGen = localGen
            matchMemoExternalGen = externalGen
        }
        matchMemo[key] = result
        matchMemoLock.unlock()
        return result
    }

    private static nonisolated let matchMemoLock = NSLock()
    private static nonisolated(unsafe) var matchMemo: [String: MLXModel?] = [:]
    private static nonisolated(unsafe) var matchMemoLocalGen: UInt64 = .max
    private static nonisolated(unsafe) var matchMemoExternalGen =
        ExternalModelLocator.CatalogGeneration(registry: .max, snapshot: .max)

    nonisolated static func matchInstalledMLXModel(
        named name: String,
        in models: [MLXModel]
    ) -> MLXModel? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let key = trimmed.lowercased()

        // A full installed id is the stable identity and must win even when a
        // different organization has a bundle with the same final component.
        if let match = models.first(where: { $0.id.lowercased() == key }) {
            return match
        }

        // Short bundle aliases remain convenient only when they identify one
        // stable installed id. Silently choosing the first of two
        // `Org-A/Shared` / `Org-B/Shared` bundles can load or batch the wrong
        // model, so ambiguous aliases fail resolution instead.
        let shortMatches = models.filter { model in
            model.id.split(separator: "/").last.map(String.init)?.lowercased() == key
        }
        let stableIds = Set(shortMatches.map { $0.id.lowercased() })
        guard stableIds.count == 1 else { return nil }
        return shortMatches.first
    }

    /// Find an installed model by user-provided name, returning the canonical
    /// picker key and model id. Callers that need files inside the bundle must
    /// use `findInstalledMLXModel(named:)` and `MLXModel.localDirectory` so
    /// externally-discovered and symlinked bundles keep their real path.
    nonisolated static func findInstalledModel(named name: String) -> (name: String, id: String)? {
        guard let match = findInstalledMLXModel(named: name) else { return nil }
        let repo =
            match.id.split(separator: "/").last.map(String.init)?.lowercased()
            ?? name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (repo, match.id)
    }

    /// Cache-only variant of `findInstalledModel(named:)` for main-thread /
    /// view-body callers: never waits on the disk scan (returns nil misses
    /// until it lands).
    nonisolated static func findInstalledModelFromCache(named name: String) -> (
        name: String, id: String
    )? {
        guard let match = findInstalledMLXModelFromCache(named: name) else { return nil }
        let repo =
            match.id.split(separator: "/").last.map(String.init)?.lowercased()
            ?? name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (repo, match.id)
    }
}

// MARK: - Hugging Face discovery helpers

extension ModelManager {
    struct HFModel: Decodable, Sendable {
        let id: String
        let tags: [String]?
        let pipeline_tag: String?
        let siblings: [HuggingFaceService.RepoFile]?
        let lastModified: String?
        let downloads: Int?
    }

    /// Build the HF models API URL
    fileprivate static func makeHFModelsURL(author: String?, search: String, limit: Int) -> URL? {
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "huggingface.co"
        comps.path = "/api/models"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "full", value: "1"),
            URLQueryItem(name: "sort", value: "downloads"),
        ]
        if let author, !author.isEmpty { items.append(URLQueryItem(name: "author", value: author)) }
        if !search.isEmpty { items.append(URLQueryItem(name: "search", value: search)) }
        comps.queryItems = items
        return comps.url
    }

    /// Resolve the accurate download size for `repoId`, preferring the
    /// `ModelSizeCache` and only hitting the network when the cache is
    /// missing or its revision no longer matches `revision`.
    ///
    /// "Download size" here is the sum of just the files Osaurus actually
    /// writes to disk (the `ModelDownloadService.downloadFilePatterns`
    /// set), not the whole-repo `usedStorage` HF reports — that over-counts
    /// READMEs, `.gitattributes`, alternate-format weights, etc.
    ///
    /// `revision` is the HF `lastModified` string from the org listing.
    /// When it matches the cached entry we skip the network entirely, so a
    /// steady-state launch issues no tree requests at all. When `nil`
    /// (callers without a cheap revision signal) the cache's TTL applies.
    fileprivate static func resolveDownloadSize(
        repoId: String,
        revision: String?
    ) async -> Int64? {
        if let cached = ModelSizeCache.bytes(forId: repoId, matchingRevision: revision),
            ModelSizeCache.bytes(forId: ModelSSDResidency.weightFilesCacheKey(repoId), matchingRevision: revision) != nil {
            return cached
        }
        let fetched = await HuggingFaceService.shared.estimateTotalSize(
            repoId: repoId,
            patterns: ModelDownloadService.downloadFilePatterns,
            excludedFiles: ModelDownloadService.downloadExcludedFiles,
            revision: revision
        )
        if let fetched {
            ModelSizeCache.record(id: repoId, bytes: fetched, revision: revision)
        }
        return fetched
    }

    /// Request HF models at URL
    fileprivate static func requestHFModels(at url: URL) async throws -> [HFModel] {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        HuggingFaceAuth.authorize(&request)
        let (data, response) = try await GlobalProxySettings.sharedSession().data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            return []
        }
        do {
            return try JSONDecoder().decode([HFModel].self, from: data)
        } catch {
            return []
        }
    }

    /// Cached HF timestamp formatters. Building an `ISO8601DateFormatter` (or
    /// changing its `formatOptions`) re-initialises the underlying ICU
    /// formatter, which loads locale symbol tables. Doing that once per repo
    /// for a 200-entry org listing hung the main thread (APPLE-MACOS-38J).
    /// Formatters are configured once and only read afterwards, which is
    /// thread-safe for `ISO8601DateFormatter`.
    nonisolated(unsafe) private static let hfTimestampFractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated(unsafe) private static let hfTimestampPlainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Parse a HF `lastModified` ISO8601 string into a `Date`.
    nonisolated static func parseHFTimestamp(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        if let d = hfTimestampFractionalFormatter.date(from: s) { return d }
        return hfTimestampPlainFormatter.date(from: s)
    }

    /// Map HF tags to a known `model_type` string when possible.
    /// Returns the first tag that matches the VLM type registry, otherwise nil
    /// (auto-fetched LLM entries fall back to post-download detection).
    nonisolated fileprivate static func inferModelType(from tags: [String]?) -> String? {
        guard let tags else { return nil }
        for tag in tags {
            if VLMDetection.isVLM(modelType: tag) { return tag }
        }
        return nil
    }

    func mergeAvailable(
        with newModels: [MLXModel],
        refreshLocalInstallationMetadata: Bool = false
    ) {
        // Repo tail (everything after the last "/") is the basename a user actually
        // recognises; when two ids share a tail, treat them as the same model — this
        // collapses cases like flat-layout `Nemotron-3-...` colliding with curated
        // `OsaurusAI/Nemotron-3-...`.
        func tail(_ id: String) -> String {
            (id.split(separator: "/").last.map(String.init) ?? id).lowercased()
        }

        var existingLower: Set<String> = Set(
            (availableModels + suggestedModels).map { $0.id.lowercased() }
        )
        var existingTails: [String: MLXModel] = [:]
        for m in availableModels + suggestedModels {
            existingTails[tail(m.id)] = m
        }

        var appended: [MLXModel] = []
        var replacements: [(oldId: String, new: MLXModel)] = []
        var refreshedExactMatch = false

        for m in newModels {
            let key = m.id.lowercased()
            if existingLower.contains(key) {
                // An exact local/curated id collision used to discard the
                // local entry wholesale, including its authoritative bundle
                // size. Refresh only installation metadata so editorial
                // catalog fields still win. Only background local discovery
                // may take this path; registry and Hub merges must never be
                // mistaken for installed metadata just because a future
                // response also carries a byte estimate.
                if refreshLocalInstallationMetadata {
                    if let idx = availableModels.firstIndex(where: {
                        $0.id.caseInsensitiveCompare(m.id) == .orderedSame
                    }) {
                        let merged = availableModels[idx]
                            .mergingLocalInstallationMetadata(from: m)
                        availableModels[idx] = merged
                        refreshedExactMatch = true
                    } else if !appended.contains(where: {
                        $0.id.caseInsensitiveCompare(m.id) == .orderedSame
                    }), let suggested = suggestedModels.first(where: {
                        $0.id.caseInsensitiveCompare(m.id) == .orderedSame
                    }) {
                        // Installed, but known only as a suggestion: an
                        // OsaurusAI org auto-fetch can land before the local
                        // scan. `availableModels` is the installed inventory
                        // for the sidebar count, the config catalog and spawn
                        // setup checks, so the bundle joins it here, keeping
                        // the suggestion's editorial fields.
                        appended.append(suggested.mergingLocalInstallationMetadata(from: m))
                    }
                    if let idx = suggestedModels.firstIndex(where: {
                        $0.id.caseInsensitiveCompare(m.id) == .orderedSame
                    }) {
                        let merged = suggestedModels[idx]
                            .mergingLocalInstallationMetadata(from: m)
                        suggestedModels[idx] = merged
                        refreshedExactMatch = true
                    }
                }
                continue
            }

            let mTail = tail(m.id)
            if let existing = existingTails[mTail], existing.id.lowercased() != key {
                // Tail collision: prefer the entry that's actually on disk so users
                // never see a duplicate "downloaded vs not-downloaded" pair.
                if m.isDownloaded && !existing.isDownloaded {
                    replacements.append((oldId: existing.id, new: m))
                    existingLower.insert(key)
                    existingTails[mTail] = m
                }
                continue
            }

            existingLower.insert(key)
            existingTails[mTail] = m
            appended.append(m)
        }

        for r in replacements {
            if let idx = availableModels.firstIndex(where: { $0.id == r.oldId }) {
                availableModels[idx] = r.new
            } else if let idx = suggestedModels.firstIndex(where: { $0.id == r.oldId }) {
                // Suggested entry's id pointed at a path the user doesn't
                // actually have on disk (curated `OsaurusAI/Foo` vs the user's
                // flat `Foo`). Drop the curated entry from suggested and add
                // the on-disk one to available — otherwise the model shows
                // twice (once "downloaded", once "not downloaded").
                suggestedModels.remove(at: idx)
                availableModels.append(r.new)
            } else {
                availableModels.append(r.new)
            }
        }

        guard !appended.isEmpty || !replacements.isEmpty || refreshedExactMatch else { return }
        availableModels.append(contentsOf: appended)
        downloadService.syncStates(for: appended + replacements.map { $0.new })
    }
}

// MARK: - OsaurusAI org auto-discovery

extension ModelManager {
    /// HF org whose entire repo listing is auto-discovered into the Recommended tab.
    fileprivate static let osaurusOrgAuthor = "OsaurusAI"
    /// Keep this above the org's current repository count so low-download and
    /// newly published models are not truncated from the downloads-sorted API.
    fileprivate static let osaurusOrgFetchLimit = 200

    /// True if `id` is `"<osaurusOrgAuthor>/<repo>"` (case-insensitive).
    fileprivate static func isOsaurusOrgRepo(_ id: String) -> Bool {
        guard let org = id.split(separator: "/").first.map(String.init) else { return false }
        return org.caseInsensitiveCompare(osaurusOrgAuthor) == .orderedSame
    }

    /// Builds an `MLXModel` for an HF repo that isn't in the curated list.
    /// The use-case pill is inferred where the HF metadata supports it
    /// (multimodal tags → Vision) so auto-fetched cards aren't all blank
    /// next to curated ones.
    nonisolated static func makeAutoFetchedModel(from hf: HFModel) -> MLXModel {
        let modelType = inferModelType(from: hf.tags)
        let isDecision = Self.isDecisionCatalogEligible(
            id: hf.id, pipelineTag: hf.pipeline_tag, tags: hf.tags, files: hf.siblings?.map(\.rfilename)
        )
        let isMultimodal =
            modelType.map { VLMDetection.isVLM(modelType: $0) } ?? false
            || (hf.pipeline_tag?.lowercased() == "image-text-to-text")
        return MLXModel(
            id: hf.id,
            name: ModelMetadataParser.friendlyName(from: hf.id),
            description: "From OsaurusAI on Hugging Face.",
            downloadURL: "https://huggingface.co/\(hf.id)",
            modelType: modelType,
            releasedAt: parseHFTimestamp(hf.lastModified),
            downloads: hf.downloads,
            useCase: isMultimodal && !isDecision ? .vision : nil,
            isDecision: isDecision
        )
    }

    /// Fetch every repo published under the OsaurusAI org from HF and merge
    /// them into `suggestedModels`. Curated entries always win on duplicate
    /// IDs so editorial descriptions and Top-Pick flags survive.
    func loadOsaurusAIOrgModels() async {
        guard
            let url = Self.makeHFModelsURL(
                author: Self.osaurusOrgAuthor,
                search: "",
                limit: Self.osaurusOrgFetchLimit
            )
        else { return }

        let fetched = (try? await Self.requestHFModels(at: url)) ?? []
        guard !fetched.isEmpty else { return }

        // Other panels own guards, embeddings and image/speech pipelines.
        // Decision bundles share this downloader, but carry their task so
        // chat selectors continue to exclude them. Curated entries merge
        // separately and never pass through this discovery gate.
        let raw = fetched.filter {
            Self.isChatCatalogEligible(id: $0.id, pipelineTag: $0.pipeline_tag, tags: $0.tags)
                || Self.isDecisionCatalogEligible(
                    id: $0.id, pipelineTag: $0.pipeline_tag, tags: $0.tags, files: $0.siblings?.map(\.rfilename)
                )
        }
        guard !raw.isEmpty else { return }

        let curatedIds = Self.curatedSuggestedIds
        // Build the auto-fetched cards off the main actor: up to
        // `osaurusOrgFetchLimit` repos are mapped (timestamp parsing, VLM
        // type inference), which must not block the UI at launch.
        let autoFetched: [MLXModel] = await Task.detached(priority: .utility) {
            raw
                .filter { !curatedIds.contains($0.id.lowercased()) }
                .map { Self.makeAutoFetchedModel(from: $0) }
        }.value

        var statsById: [String: Int] = [:]
        // HF `lastModified` per repo — the revision used to gate the size
        // cache so we only re-fetch a repo's tree when it actually changes.
        var revisionById: [String: String] = [:]
        for hf in raw {
            if let count = hf.downloads {
                statsById[hf.id.lowercased()] = count
            }
            if let revision = hf.lastModified {
                revisionById[hf.id.lowercased()] = revision
            }
        }

        // Repos to size: every repo in the org listing plus any curated
        // entries that aren't OsaurusAI-org-published (e.g.
        // `lmstudio-community/gpt-oss-*`, `LiquidAI/...`) so their sizes get
        // fetched + cached too. Curated repos absent from the listing have
        // no `lastModified`, so they fall back to the cache's TTL.
        var repoIdsToSize: [String] = raw.map { $0.id }
        var seenSizeIds = Set(repoIdsToSize.map { $0.lowercased() })
        for model in Self.curatedSuggestedModels where seenSizeIds.insert(model.id.lowercased()).inserted {
            repoIdsToSize.append(model.id)
        }

        // The /api/models listing endpoint doesn't return file sizes, so
        // fan out one tree request per repo that needs (re)sizing. The
        // revision gate means cached repos resolve without any network, so
        // a steady-state refresh issues just the single listing request.
        // URLSession multiplexes the rest over a few HTTP/2 connections.
        let sizesById: [String: Int64] = await withTaskGroup(of: (String, Int64?).self) { group in
            for repoId in repoIdsToSize {
                let revision = revisionById[repoId.lowercased()]
                group.addTask {
                    (
                        repoId.lowercased(),
                        await Self.resolveDownloadSize(repoId: repoId, revision: revision)
                    )
                }
            }
            var collected: [String: Int64] = [:]
            for await (key, value) in group {
                if let value { collected[key] = value }
            }
            return collected
        }

        // Discover table storage from tensor metadata for every repo. Tags and product names are not
        // reliable architecture contracts; negative results are revision-cached too.
        let ngramCandidates = repoIdsToSize
        let cachedSSD = Dictionary(uniqueKeysWithValues: ngramCandidates.compactMap { repoId -> (String, Int64)? in
            let key = repoId.lowercased()
            guard let bytes = ModelSSDResidency.cachedBytes(repoId: repoId, revision: revisionById[key]) else { return nil }
            return (key, bytes)
        })
        // Publish catalog sizes immediately. Header inspections must not delay first paint or downloads.
        applyOsaurusOrgFetch(
            autoFetched: autoFetched, statsById: statsById, sizesById: sizesById, ssdById: cachedSSD)
        await withTaskGroup(of: (String, Int64?).self) { group in
            var pending = ngramCandidates.makeIterator()
            func add(_ repoId: String) {
                let revision = revisionById[repoId.lowercased()]
                group.addTask {
                    (repoId.lowercased(), await ModelSSDResidency.remoteNGramBytes(repoId: repoId, revision: revision))
                }
            }
            // Header responses are bounded but may be large; cap concurrent inspections.
            for _ in 0..<8 { if let repoId = pending.next() { add(repoId) } }
            for await (key, value) in group {
                if let value { applyResolvedSSDResidentBytes(value, for: key) }
                if let repoId = pending.next() { add(repoId) }
            }
        }
    }

    /// Replace the auto-fetched portion of `suggestedModels` while preserving
    /// curated entries (and any unrelated entries that may have been added).
    /// Internal so tests can drive the merge without hitting the network.
    /// `statsById` carries HF Hub `downloads` counts; `sizesById` carries
    /// per-repo download-size byte counts (sum of the files Osaurus
    /// downloads, resolved via `ModelSizeCache` + the tree API). Both flow
    /// into curated entries and auto-fetched entries at merge time.
    func applyOsaurusOrgFetch(
        autoFetched: [MLXModel],
        statsById: [String: Int] = [:],
        sizesById: [String: Int64] = [:],
        ssdById: [String: Int64] = [:]
    ) {
        let curatedIds = Self.curatedSuggestedIds
        let enrich: (MLXModel) -> MLXModel = { model in
            let key = model.id.lowercased()
            return
                model
                .withDownloads(statsById[key] ?? model.downloads)
                .withDownloadSize(sizesById[key])
                .withWeightSize(ModelSizeCache.bytes(forId: ModelSSDResidency.weightFilesCacheKey(model.id)))
                .withSSDResidentBytes(ssdById[key])
        }
        let curated = Self.curatedSuggestedModels.map(enrich)
        let enrichedAutoFetched =
            autoFetched
            .filter { !Self.retiredOsaurusOrgIds.contains($0.id.lowercased()) }
            .filter { !Self.panelOwnedOrgIds.contains($0.id.lowercased()) }
            .map(enrich)

        // Installation evidence is sticky across a refresh. The curated and
        // org entries built above are fresh structs that resolve to the
        // managed models directory; the entries they replace may already
        // carry the `bundleDirectory` / provenance a local-discovery merge
        // folded in. The org fetch carries editorial data and must never
        // erase on-disk evidence, otherwise every externally installed bundle
        // whose id is also a suggestion flipped to not-downloaded on the
        // Models page each time the listing landed.
        var installedByLowerId: [String: MLXModel] = [:]
        for model in suggestedModels + availableModels where model.hasLocalInstallationEvidence {
            let key = model.id.lowercased()
            if installedByLowerId[key] == nil { installedByLowerId[key] = model }
        }

        // Drop previous OsaurusAI auto-fetched entries, keeping curated and
        // any non-OsaurusAI entries other code may have injected.
        let preserved = suggestedModels.filter { model in
            let key = model.id.lowercased()
            if curatedIds.contains(key) { return false }
            return !Self.isOsaurusOrgRepo(model.id)
        }

        var merged: [MLXModel] = curated + preserved
        var seen = Set(merged.map { $0.id.lowercased() })
        for model in enrichedAutoFetched {
            let key = model.id.lowercased()
            if seen.insert(key).inserted {
                merged.append(model)
            }
        }

        merged = merged.map { model in
            guard let installed = installedByLowerId[model.id.lowercased()] else { return model }
            return model.mergingLocalInstallationMetadata(from: installed)
        }

        suggestedModels = merged
        downloadService.syncStates(for: merged)
    }

    /// Public refresh entry point used by the Recommended tab's refresh button.
    func refreshSuggestedModels() async {
        isLoadingSuggested = true
        await loadOsaurusAIOrgModels()
        await refreshModelUpdates(force: true)
        isLoadingSuggested = false
    }
}

// MARK: - Local discovery and input parsing helpers

extension ModelManager {
    /// Parse a user-provided text into a Hugging Face repo id ("org/repo") if possible.
    static func parseHuggingFaceRepoId(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let host = url.host?.lowercased(), host == "huggingface.co" {
            let components = url.pathComponents.filter { $0 != "/" }
            if components.count >= 2 {
                return "\(components[0])/\(components[1])"
            }
            return nil
        }
        // Raw org/repo
        if trimmed.contains("/") {
            let parts = trimmed.split(separator: "/").map(String.init)
            if parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty {
                return "\(parts[0])/\(parts[1])"
            }
        }
        return nil
    }

    // MARK: - Local Models Cache (in-memory, cleared on app restart)
    private static nonisolated let localModelsCacheCondition = NSCondition()
    private static nonisolated(unsafe) var cachedLocalModels: [MLXModel]?
    /// Bumped whenever `cachedLocalModels` changes (invalidate or scan
    /// landing). Combined with `ExternalModelLocator.registryGeneration()`
    /// this versions the full merged model list for read-side memo caches.
    private static nonisolated(unsafe) var localModelsCacheGen: UInt64 = 0
    private static nonisolated(unsafe) var localModelsScanInFlight = false
    private static nonisolated let localModelsScanWaitLimit: TimeInterval = 10
    private static nonisolated(unsafe) var lastLocalModelsScanDiagnostic: [String: Any]?
    nonisolated(unsafe) static var scanLocalModelsOverrideForTests: ((URL) -> [MLXModel])?
    nonisolated(unsafe) static var localModelsScanWaitLimitOverrideForTests: TimeInterval?
    nonisolated(unsafe) static var localModelsScanFinishedForTests: (@Sendable () -> Void)?
    nonisolated(unsafe) static var localModelsDispatchWaitingForTests: (@Sendable () -> Void)?

    public nonisolated static func invalidateLocalModelsCache() {
        localModelsCacheCondition.lock()
        cachedLocalModels = nil
        localModelsScanInFlight = false
        localModelsCacheGen &+= 1
        localModelsCacheCondition.broadcast()
        localModelsCacheCondition.unlock()
        MLXModelDownloadCache.invalidateAll()
        LocalReasoningCapability.invalidate()
        LocalGenerationDefaults.invalidate()
    }

    nonisolated static func localModelsScanDiagnosticJSONObject() -> [String: Any]? {
        localModelsCacheCondition.lock()
        let diagnostic = lastLocalModelsScanDiagnostic
        localModelsCacheCondition.unlock()
        return diagnostic
    }

    /// Run the blocking local-model discovery off the main actor.
    /// `discoverLocalModels()` waits (up to 10s) on the background scan, so it
    /// is dispatched to a GCD queue that can grow on demand. Calling it
    /// directly from an `async` context would block a Swift cooperative-pool
    /// thread for the duration of that wait and can starve the pool (delaying
    /// every other in-flight `Task`); the continuation suspends the caller
    /// instead of blocking it.
    nonisolated static func discoverLocalModelsOffMain() async -> [MLXModel] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: discoverLocalModels())
            }
        }
    }

    /// Wait until the launch-time managed-model scan has actually published
    /// its cache. Unlike `discoverLocalModels()`, this dispatch-only gate does
    /// not treat the ordinary 10-second UI protection timeout as an
    /// authoritative empty catalog. It is used only when a request must
    /// validate an already-persisted explicit model option before generation.
    nonisolated static func awaitLocalModelsCacheReadyForDispatch() async {
        if isLocalModelsCacheWarm { return }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                localModelsCacheCondition.lock()
                while cachedLocalModels == nil {
                    if !localModelsScanInFlight {
                        startLocalModelsScanLocked()
                    }
                    localModelsDispatchWaitingForTests?()
                    localModelsCacheCondition.wait()
                }
                localModelsCacheCondition.unlock()
                continuation.resume()
            }
        }
    }

    /// Discover locally downloaded models. Cached until invalidated by model download/delete.
    nonisolated static func discoverLocalModels() -> [MLXModel] {
        func waitForLocalModelsScan(until deadline: Date) -> [MLXModel]? {
            while localModelsScanInFlight && cachedLocalModels == nil {
                if !localModelsCacheCondition.wait(until: deadline) {
                    break
                }
            }
            return cachedLocalModels
        }

        localModelsCacheCondition.lock()
        if let cached = cachedLocalModels {
            localModelsCacheCondition.unlock()
            return mergeExternalModels(into: cached)
        }

        // Cache miss: the call below parks on `localModelsCacheCondition.wait`
        // (up to `localModelsScanWaitLimit`, ~10s) for the background scan. On
        // the main thread that is a user-visible hang/beachball — UI and hot
        // paths (chat greeting, residency planning) must call
        // `discoverLocalModelsOffMain()` instead. Surface a regression loudly
        // rather than letting it silently beachball; behavior is unchanged.
        if Thread.isMainThread {
            Self.discoveryLog.error(
                "discoverLocalModels() called on the MAIN THREAD with a cold cache — it may block up to \(localModelsScanWaitLimitOverrideForTests ?? localModelsScanWaitLimit, privacy: .public)s. Use discoverLocalModelsOffMain() from UI/handoff paths."
            )
        }

        if localModelsScanInFlight {
            let waitLimit = localModelsScanWaitLimitOverrideForTests ?? localModelsScanWaitLimit
            let cached = waitForLocalModelsScan(until: Date().addingTimeInterval(waitLimit)) ?? []
            localModelsCacheCondition.unlock()
            return mergeExternalModels(into: cached)
        }

        let waitLimit = localModelsScanWaitLimitOverrideForTests ?? localModelsScanWaitLimit
        let deadline = Date().addingTimeInterval(waitLimit)
        startLocalModelsScanLocked()

        if let cached = waitForLocalModelsScan(until: deadline) {
            localModelsCacheCondition.unlock()
            return mergeExternalModels(into: cached)
        } else {
            let cached = cachedLocalModels ?? []
            localModelsCacheCondition.unlock()
            return mergeExternalModels(into: cached)
        }
    }

    /// True once the background disk scan has populated the local-models
    /// cache. Lets memoizing callers distinguish "model not installed" from
    /// "scan hasn't landed yet" when using the non-blocking lookups.
    nonisolated static var isLocalModelsCacheWarm: Bool {
        localModelsCacheCondition.lock()
        defer { localModelsCacheCondition.unlock() }
        return cachedLocalModels != nil
    }

    /// Local models from the warm cache, never waiting on a scan. On a cold
    /// cache this kicks off the background scan and returns the (possibly
    /// empty) current state immediately — callers re-render once the scan
    /// lands via their normal refresh ticks. This is the only local-models
    /// entry point safe to call from a view body on the main thread.
    nonisolated static func localModelsSnapshotNonBlocking() -> [MLXModel] {
        localModelsCacheCondition.lock()
        let cached = cachedLocalModels
        if cached == nil && !localModelsScanInFlight {
            startLocalModelsScanLocked()
        }
        localModelsCacheCondition.unlock()
        return mergeExternalModels(into: cached ?? [])
    }

    /// Kick off the background disk scan. Caller must hold
    /// `localModelsCacheCondition` with `localModelsScanInFlight == false`.
    private nonisolated static func startLocalModelsScanLocked() {
        localModelsScanInFlight = true
        // Invalidation starts a new catalog generation without waiting for old
        // filesystem work. Only the scan that still owns this generation may
        // publish or clear the current in-flight flag.
        let scanGeneration = localModelsCacheGen
        let finishedForTests = localModelsScanFinishedForTests
        DispatchQueue.global(qos: .utility).async {
            defer { finishedForTests?() }
            let scanned = scanLocalModels()

            localModelsCacheCondition.lock()
            guard localModelsCacheGen == scanGeneration else {
                localModelsCacheCondition.unlock()
                return
            }
            cachedLocalModels = scanned
            localModelsScanInFlight = false
            localModelsCacheGen &+= 1
            localModelsCacheCondition.broadcast()
            localModelsCacheCondition.unlock()

            // A cold scan may outlive discoverLocalModels()'s bounded wait.
            // In that case launch-time picker builders have already published
            // their partial snapshot, so merely filling cachedLocalModels is
            // invisible until some unrelated download/provider event happens.
            // Publish completion after the cache is ready so every local-model
            // consumer rebuilds from the finished scan. The next discovery is
            // cache-only, so this cannot recursively start another scan.
            NotificationCenter.default.post(name: .localModelsChanged, object: nil)

            // Warm the per-model capability caches while still on the scan
            // queue. Both are lazily computed from on-disk config files, and a
            // cold lookup otherwise happens on the main thread the first time
            // a model is clicked or rendered (chat-template read, config.json
            // vision probe) — an observed hang under disk pressure.
            for model in scanned {
                _ = LocalReasoningCapability.capability(forModelId: model.id)
                _ = DeclaredReasoningEffort.declaration(forModelId: model.id)
                _ = VLMDetection.isVLM(modelId: model.id)
            }
        }
    }

    private nonisolated static func mergeExternalModels(into scanned: [MLXModel]) -> [MLXModel] {
        // Append externally-discovered bundles (HF cache, LM Studio, custom folders). Read
        // from the locator's non-blocking snapshot: this runs on view-body
        // call paths, and the locator's cold build reads every bundle's
        // config.json plus weight sizes. A background rescan is reflected
        // without invalidating the disk-scan cache above. Locally-present
        // models win on id collision.
        let external = ExternalModelLocator.modelsSnapshotNonBlocking()
        guard !external.isEmpty else { return scanned }
        let scannedIds = Set(scanned.map { $0.id.lowercased() })
        return scanned + external.filter { !scannedIds.contains($0.id.lowercased()) }
    }

    private nonisolated static func scanLocalModels() -> [MLXModel] {
        let root = DirectoryPickerService.effectiveModelsDirectory()
        if let override = scanLocalModelsOverrideForTests {
            return override(root)
        }
        return scanLocalModels(at: root)
    }

    /// Internal entry point used by tests so they can supply a fixture root.
    /// Detects both the flat (`<root>/<modelDir>/`) and nested (`<root>/<org>/<repo>/`)
    /// layouts.
    internal nonisolated static func scanLocalModels(
        at root: URL,
        diagnosticHandler: (([String: Any]) -> Void)? = nil
    ) -> [MLXModel] {
        let fm = FileManager.default
        // Nested scans shadow `root` with the publisher directory. Keep the inventory root
        // for logical bundle paths so <root>/<publisher>/<model> never duplicates publisher.
        let inventoryRoot = root
        var rootIsDir: ObjCBool = false
        let rootExists = fm.fileExists(atPath: root.path, isDirectory: &rootIsDir)
        let rootReadable = access(root.path, R_OK | X_OK) == 0

        func publishDiagnostic(status: String, modelCount: Int, error: String?, currentPath: String? = nil) {
            let diagnostic: [String: Any] = [
                "root": root.path,
                "root_exists": rootExists,
                "root_is_directory": rootExists && rootIsDir.boolValue,
                "root_readable": rootReadable,
                "status": status,
                "current_path": currentPath as Any? ?? NSNull(),
                "model_count": modelCount,
                "error": error as Any? ?? NSNull(),
                "scanned_at": Date().ISO8601Format(),
            ]
            localModelsCacheCondition.lock()
            lastLocalModelsScanDiagnostic = diagnostic
            localModelsCacheCondition.unlock()
            // Synchronous per-invocation observation remains valid even when
            // another background scan replaces the global last diagnostic.
            diagnosticHandler?(diagnostic)
        }
        publishDiagnostic(status: "started", modelCount: 0, error: nil)

        guard rootExists, rootIsDir.boolValue else {
            publishDiagnostic(status: "failed", modelCount: 0, error: "Model root is missing or is not a directory.")
            return []
        }

        var models: [MLXModel] = []
        var scanError: String?

        func exists(_ base: URL, _ name: String) -> Bool {
            access(base.appendingPathComponent(name).path, F_OK) == 0
        }

        func directoryEntryNames(_ dir: URL) -> [String]? {
            errno = 0
            guard let handle = opendir(dir.path) else { return nil }
            defer { closedir(handle) }

            var names: [String] = []
            while let entry = readdir(handle) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                    pointer.withMemoryRebound(
                        to: CChar.self,
                        capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)
                    ) { cString in
                        String(cString: cString)
                    }
                }
                if name != "." && name != ".." {
                    names.append(name)
                }
            }
            return names
        }

        /// Resolve symlinks and return the real directory URL, or `nil` if the entry is not a directory.
        func resolvedDirectory(_ url: URL) -> URL? {
            let resolved = url.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            return resolved
        }

        func isGGUFSidecarOrSecondaryShard(_ filename: String) -> Bool {
            let lower = filename.lowercased()
            if lower.contains("mmproj") { return true }
            if lower.range(of: #"-\d{5}-of-\d{5}\.gguf$"#, options: .regularExpression) != nil,
                lower.range(of: #"-00001-of-\d{5}\.gguf$"#, options: .regularExpression) == nil
            {
                return true
            }
            return false
        }

        /// True when a config-less directory holds subdirectories or multiple
        /// independent `.gguf` models (i.e. a publisher/library container that
        /// should be descended into rather than registered as one bundle).
        func isGGUFContainerDirectory(_ dir: URL) -> Bool {
            guard !exists(dir, "config.json"),
                let names = directoryEntryNames(dir)
            else { return false }
            var distinctGGUFs = 0
            for name in names where !name.hasPrefix(".") {
                if name.lowercased().hasSuffix(".gguf") {
                    if isGGUFSidecarOrSecondaryShard(name) { continue }
                    distinctGGUFs += 1
                    if distinctGGUFs > 1 { return true }
                } else if resolvedDirectory(dir.appendingPathComponent(name)) != nil {
                    return true
                }
            }
            return false
        }

        /// True when TREX is linked, registered, and selected for `id`/`name`,
        /// and `TrexBundleInspector` confirms the bundle at `url` (GGUF, EXL3,
        /// NVFP4, MXFP4/8, JANG*, MLX, etc.) can be loaded.
        func isTrexAdmittedBundle(_ url: URL, id: String, name: String) -> Bool {
            guard LocalRuntimeBackends.isTrexTextAvailable,
                let inspector = LocalRuntimeBackends.trexBundleInspector,
                LocalRuntimeBackendStore.shared.resolvedEngine(
                    for: .text,
                    modelId: id,
                    modelName: name
                ) == .trex
            else { return false }
            return inspector.canLoad(directory: url)
        }

        /// True if `dir` contains config.json + a recognised tokenizer + model weights,
        /// or is a TREX-admitted bundle when TREX is linked and selected.
        ///
        /// Keep this probe bounded. Some local model roots point through
        /// symlinks to large external-drive bundles; a full directory listing
        /// can block the `/models` API path even though Hugging Face-style
        /// bundles expose stable weight sentinels.
        func isModelBundle(_ dir: URL, id: String, name: String) -> Bool {
            if exists(dir, "config.json") {
                let hasTokenizerJSON = exists(dir, "tokenizer.json")
                let hasBPE =
                    exists(dir, "merges.txt")
                    && (exists(dir, "vocab.json") || exists(dir, "vocab.txt"))
                let hasSentencePiece =
                    exists(dir, "tokenizer.model") || exists(dir, "spiece.model")
                if hasTokenizerJSON || hasBPE || hasSentencePiece {
                    if exists(dir, "model.safetensors") || exists(dir, "model.safetensors.index.json") {
                        return true
                    }

                    // Common sharded names used by HF exports. Do not list plausible
                    // model leaves here: external-drive bundles can block in opendir.
                    // A bounded sentinel probe stays responsive and still covers high
                    // shard counts seen in local JANG/JANGTQ bundles.
                    for total in 1 ... 4096 {
                        if exists(dir, "model-00001-of-\(String(format: "%05d", total)).safetensors") {
                            return true
                        }
                    }
                }
            }
            if isGGUFContainerDirectory(dir) {
                return false
            }
            return isTrexAdmittedBundle(dir, id: id, name: name)
        }

        func isModelLikeLeaf(_ dir: URL) -> Bool {
            exists(dir, "config.json")
                || exists(dir, "model.safetensors.index.json")
                || exists(dir, "model.safetensors")
                || exists(dir, "model_index.json")
                || exists(dir, "tokenizer.json")
                || exists(dir, "processor_config.json")
                || exists(dir, "preprocessor_config.json")
                || exists(dir, "audio_config.json")
                || exists(dir, "video_config.json")
        }

        func shouldDescendIntoLocalModelCandidate(_ entry: URL) -> Bool {
            let name = entry.lastPathComponent.lowercased()
            let skippedInfrastructureDirectories: Set<String> = [
                "__pycache__",
                "sources",
                "source",
                "cache",
                "tokenizer",
                "text_encoder",
                "transformer",
                "vae",
            ]
            return !skippedInfrastructureDirectories.contains(name)
        }

        func isLikelyOrganizationContainer(_ entry: URL) -> Bool {
            let name = entry.lastPathComponent
            // Model-leaf directory names carry several hyphen-separated parts
            // (e.g. "gemma-4-12B-it-qat-MXFP4"); organization containers are
            // short ("google", "JANGQ"). Hyphen count is the primary signal.
            guard name.split(separator: "-").count <= 2 else { return false }
            // Allow a domain-style org name such as "dealign.ai": a single dot
            // separating a short alphabetic top-level suffix. Without this,
            // every bundle under ~/models/dealign.ai/ (LFM2.5, Qwen3.6-MTP,
            // DeepSeek-V4) is silently invisible to discovery, while a
            // version-dotted model leaf like "laguna-xs.2" is still rejected
            // (its suffix "2" is non-alphabetic).
            let dotParts = name.split(separator: ".")
            if dotParts.count == 1 { return true }
            if dotParts.count == 2,
                let suffix = dotParts.last,
                (2 ... 4).contains(suffix.count),
                suffix.allSatisfy({ $0.isLetter })
            {
                return true
            }
            return false
        }

        // Three layouts are supported and may coexist under the same root:
        //   1. Flat:        <root>/<modelDir>/{config.json,tokenizer.*,*.safetensors}
        //   2. Nested:      <root>/<org>/<repo>/{config.json,...}        (HF style)
        //   3. Multi-org:   <root>/<parentOrg>/<org>/<repo>/{config.json,...}
        //                                                                (when the picker points at
        //                                                                a parent dir containing
        //                                                                multiple HF-style trees,
        //                                                                e.g. `/Volumes/X/dealignai`
        //                                                                next to `/Volumes/X/jangq-ai`)
        //
        // For each top-level entry, prefer flat detection (entry IS a bundle); otherwise descend
        // and try the same heuristic at the next level. Maximum depth of 3 keeps the scan bounded
        // — anything deeper is treated as not-a-bundle.
        func scanDir(_ root: URL, prefix: [String], maxDepth: Int) {
            publishDiagnostic(status: "enumerating", modelCount: models.count, error: nil, currentPath: root.path)
            guard maxDepth > 0,
                let entryNames = directoryEntryNames(root)
            else {
                if prefix.isEmpty {
                    let code = errno
                    let message =
                        code == 0
                        ? "Unable to enumerate model root."
                        : String(cString: strerror(code))
                    scanError = "Unable to enumerate model root: \(message)"
                }
                return
            }

            let modelCountBeforeDirectPass = models.count
            for entryName in entryNames where !entryName.hasPrefix(".") {
                let rawEntry = root.appendingPathComponent(entryName)
                if entryName.lowercased().hasSuffix(".gguf") {
                    guard !isGGUFSidecarOrSecondaryShard(entryName) else { continue }
                    let resolvedFile = rawEntry.resolvingSymlinksInPath()
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: resolvedFile.path, isDirectory: &isDir), !isDir.boolValue {
                        let nameComponents = prefix + [entryName]
                        let id = nameComponents.joined(separator: "/")
                        if isTrexAdmittedBundle(resolvedFile, id: id, name: entryName) {
                            let inspection = try? LocalRuntimeBackends.trexBundleInspector?.inspect(
                                directory: resolvedFile
                            )
                            let fileSize =
                                (try? resolvedFile.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                                .map(Int64.init)
                                ?? inspection.map { Int64(clamping: $0.totalWeightBytes) }
                            let logicalURL = nameComponents.dropLast().reduce(inventoryRoot) {
                                $0.appendingPathComponent($1, isDirectory: true)
                            }.appendingPathComponent(entryName, isDirectory: false)
                            let model = MLXModel(
                                id: id,
                                name: ModelMetadataParser.friendlyName(from: id),
                                description: L("Local model (detected)"),
                                downloadURL: "https://huggingface.co/\(id)",
                                downloadSizeBytes: fileSize,
                                weightSizeBytes: fileSize,
                                ssdResidentBytes: inspection.flatMap {
                                    $0.ssdResidentBytes > 0 ? Int64(clamping: $0.ssdResidentBytes) : nil
                                },
                                modelType: inspection?.modelType,
                                bundleDirectory: logicalURL
                            )
                            models.append(model)
                        }
                    }
                    continue
                }
                let entry = root.appendingPathComponent(entryName, isDirectory: true)
                guard shouldDescendIntoLocalModelCandidate(entry) else { continue }
                guard let resolved = resolvedDirectory(entry) else { continue }
                let nameComponents = prefix + [entry.lastPathComponent]
                let id = nameComponents.joined(separator: "/")
                if isModelBundle(resolved, id: id, name: entry.lastPathComponent) {
                    let trexInspection: LocalBundleInspection? =
                        LocalRuntimeBackends.isTrexLinked
                        ? (try? LocalRuntimeBackends.trexBundleInspector?.inspect(directory: resolved))
                        : nil
                    let weightBytes =
                        MLXModel.localBundleWeightSizeBytes(at: resolved)
                        ?? trexInspection.flatMap {
                            $0.totalWeightBytes > 0 ? Int64(clamping: $0.totalWeightBytes) : nil
                        }
                    let model = MLXModel(
                        id: id,
                        name: ModelMetadataParser.friendlyName(from: id),
                        description: L("Local model (detected)"),
                        downloadURL: "https://huggingface.co/\(id)",
                        downloadSizeBytes: MLXModel.localBundleDownloadSizeBytes(at: resolved)
                            ?? weightBytes,
                        weightSizeBytes: weightBytes,
                        ssdResidentBytes: ModelSSDResidency.localSSDResidentBytes(at: resolved)
                            ?? trexInspection.map { Int64(clamping: $0.ssdResidentBytes) },
                        // The scan already runs off-main. Preserve the bundle's
                        // architecture tag here so hot UI paths can distinguish
                        // image-only from video-capable local VLMs without
                        // re-reading config.json during SwiftUI layout.
                        modelType: VLMDetection.readModelType(at: resolved) ?? trexInspection?.modelType,
                        bundleDirectory: inventoryRoot.appendingPathComponent(id, isDirectory: true)
                    )
                    models.append(model)
                }
            }

            let foundDirectBundles = models.count > modelCountBeforeDirectPass

            for entryName in entryNames where !entryName.hasPrefix(".") {
                let entry = root.appendingPathComponent(entryName, isDirectory: true)
                guard shouldDescendIntoLocalModelCandidate(entry) else { continue }
                if foundDirectBundles && !isLikelyOrganizationContainer(entry) {
                    continue
                }
                guard let resolved = resolvedDirectory(entry) else { continue }
                if isModelLikeLeaf(resolved) {
                    continue
                }
                if maxDepth > 1 {
                    let nameComponents = prefix + [entry.lastPathComponent]
                    scanDir(resolved, prefix: nameComponents, maxDepth: maxDepth - 1)
                }
            }
        }
        scanDir(root, prefix: [], maxDepth: 3)

        // De-duplicate by lowercase id
        var seen: Set<String> = []
        var unique: [MLXModel] = []
        for m in models {
            let key = m.id.lowercased()
            if !seen.contains(key) {
                seen.insert(key)
                unique.append(m)
            }
        }
        publishDiagnostic(status: scanError == nil ? "finished" : "failed", modelCount: unique.count, error: scanError)
        return unique
    }
}
