//
//  EmbeddingCatalogSource.swift
//  osaurus
//
//  Embedding models for memory, knowledge and capability search: the
//  built-in Potion model, curated popular embedders, OsaurusAI embedding
//  repos from the Hub, and embedding bundles already on this Mac. Which one
//  runs is chosen in Model Defaults → Embedding Model and applies on the
//  next launch.
//

import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class EmbeddingCatalogSource: LocalModelCatalogSource {
    private let downloads = ModelDownloadService.shared
    private var subscriptions: Set<AnyCancellable> = []
    private var didActivate = false
    private var osaurusAI: [MLXModel] = []
    private var disk = DiskState()
    private var fetchTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var needsRescan = false

    init() {
        super.init(kind: .embedding)
    }

    override var columns: [LocalModelColumn] { [.model, .size, .status] }

    override var landingAnchorId: String? { "models.embedding" }

    override var refreshHelp: String? { "Check Hugging Face for new OsaurusAI embedding models" }
    override var isRefreshing: Bool { fetchTask != nil }
    override func refresh() { fetchOsaurusAI() }

    override var footnote: String? {
        "A new search & memory model takes effect after Osaurus restarts. Search indexes rebuild in the background."
    }

    override func banner(scope: LocalModelCatalogScope) -> AnyView? {
        AnyView(EmbeddingRestartBanner())
    }

    override func activate() {
        guard !didActivate else { return }
        didActivate = true
        downloads.objectWillChange
            .throttle(for: .milliseconds(200), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in self?.rebuild() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .localModelsChanged)
            .merge(with: NotificationCenter.default.publisher(for: .embeddingSettingsChanged))
            .merge(with: NotificationCenter.default.publisher(for: LocalRuntimeBackendStore.didChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scanInstalled() }
            .store(in: &subscriptions)
        observeNearby { [weak self] in self?.rebuild() }
        scanInstalled()
        fetchOsaurusAI()
    }

    /// Reads the bundles on disk off the main thread. `rebuild` runs on every
    /// download-progress tick and must only read the result.
    private func scanInstalled() {
        guard scanTask == nil else {
            needsRescan = true
            return
        }
        let published = osaurusAI
        scanTask = Task { [weak self] in
            let disk = await Task.detached(priority: .userInitiated) {
                DiskState.read(published: published)
            }.value
            guard let self else { return }
            self.disk = disk
            self.scanTask = nil
            self.rebuild()
            if self.needsRescan {
                self.needsRescan = false
                self.scanInstalled()
            }
        }
    }

    private func fetchOsaurusAI() {
        guard fetchTask == nil else { return }
        isLoading = items.isEmpty
        fetchTask = Task { [weak self] in
            let fetched = await EmbeddingModelCatalog.fetchOsaurusAIModels()
            guard let self else { return }
            self.osaurusAI = fetched
            self.fetchTask = nil
            self.isLoading = false
            self.scanInstalled()
        }
    }

    private func rebuild() {
        let selectedId = EmbeddingSettingsStore.snapshot().effectiveModelId
        let discovered = disk.discovered
        let curated = EmbeddingModelCatalog.curated.map { entry in
            item(
                id: entry.id,
                model: entry.mlxModel,
                entry: entry,
                directory: entry.isBuiltIn ? nil : disk.directories[entry.id],
                isManaged: true,
                selectedId: selectedId
            )
        }
        let discoveredIds = Set(discovered.map { $0.id.lowercased() })
        let published = osaurusAI.filter { !discoveredIds.contains($0.id.lowercased()) }.map { model in
            item(
                id: model.id,
                model: model,
                entry: nil,
                directory: disk.directories[model.id],
                isManaged: true,
                selectedId: selectedId
            )
        }
        let local = discovered.map { model in
            item(
                id: model.id,
                model: model,
                entry: nil,
                directory: model.localDirectory,
                isManaged: !model.isExternallyOwned,
                selectedId: selectedId
            )
        }
        let downloadService = downloads
        let known = EmbeddingModelCatalog.curated.map(\.mlxModel) + osaurusAI + discovered
        items = mergingNearby(
            curated + published + local,
            localIds: { [$0.id] },
            download: { offer, _ in
                let id = offer.model.repoId ?? offer.localId
                let model =
                    known.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
                    ?? MLXModel(
                        id: id,
                        name: offer.model.name,
                        description: L("Shared by \(offer.hostName) on this network."),
                        downloadURL: "https://huggingface.co/\(id)"
                    )
                downloadService.download(model, nearby: offer.source)
            },
            decorate: { row, offer in
                let id = offer.model.repoId ?? offer.localId
                guard let status = LocalModelCatalogItem.Status.nearbyProgress(downloadService.downloadStates[id])
                else { return }
                row.status = status
                if status.isActive {
                    row.activity = downloadService.downloadActivity[id]
                    row.primaryAction = nil
                    row.onCancel = { downloadService.cancel(id) }
                }
            }
        )
    }

    private func item(
        id: String,
        model: MLXModel,
        entry: EmbeddingModelCatalog.Entry?,
        directory: URL?,
        isManaged: Bool,
        selectedId: String
    ) -> LocalModelCatalogItem {
        let isBuiltIn = entry?.isBuiltIn == true
        let isInstalled = isBuiltIn || directory != nil
        let status: LocalModelCatalogItem.Status
        switch downloads.downloadStates[id] ?? .notStarted {
        case .downloading(let progress):
            status = .inProgress(progress: progress, detail: downloads.downloadMetrics[id]?.formattedLine, isPaused: false)
        case .paused(let progress):
            status = .inProgress(progress: progress, detail: nil, isPaused: true)
        case .failed(let error):
            status = isInstalled ? .installed : .failed(error)
        case .completed, .notStarted:
            status = isInstalled ? .installed : .available
        }

        let support: EmbeddingDetection.RuntimeSupport? =
            isBuiltIn ? .model2vec : directory.flatMap { disk.support[$0] }
        let isSelected = selectedId.caseInsensitiveCompare(id) == .orderedSame
        let isRunning = EmbeddingService.modelId.caseInsensitiveCompare(id) == .orderedSame

        var subtitle: [String] = []
        if let entry {
            subtitle.append(entry.languages == "English" ? L("English") : L("Multilingual"))
        } else if let source = model.externalSource {
            subtitle.append(source)
        }

        var badges: [LocalModelCatalogItem.Badge] = []
        if isBuiltIn { badges.append(.init(text: L("Built-in"))) }
        if isRunning, EmbeddingService.vectorIndexesAvailable {
            badges.append(.init(text: L("In Use"), tone: .success))
        }
        if case .unsupported(let reason) = support {
            badges.append(.init(text: L("Not Supported"), tone: .warning, help: reason))
        }

        var facts: [LocalModelCatalogItem.Fact] = []
        if let entry {
            facts.append(.init(label: "Dimensions", value: "\(entry.dimension)"))
            facts.append(.init(label: "Family", value: entry.family))
            facts.append(.init(label: "Languages", value: entry.languages == "English" ? L("English") : L("Multilingual")))
        }
        facts.append(.init(label: "Engine", value: Self.engineName(modelId: id, support: support, family: entry?.family)))
        if entry == nil { facts.append(.init(label: "Source", value: id)) }
        if let directory {
            facts.append(.init(label: "Location", value: directory.path))
        }

        let sizeBytes = entry?.downloadSizeBytes ?? model.totalSizeEstimateBytes
        var item = LocalModelCatalogItem(
            id: id,
            name: entry?.name ?? model.name,
            subtitle: subtitle.joined(separator: " · "),
            description: entry?.summary ?? model.description,
            icon: "text.magnifyingglass",
            badges: badges,
            isTopPick: entry?.isTopPick == true,
            isDefault: isSelected && status == .installed,
            sizeText: sizeBytes.map(LocalModelCatalogFormat.bytes),
            sizeBytes: sizeBytes,
            status: status,
            huggingFaceRepo: id,
            facts: facts,
            searchHaystack: LocalModelCatalogFormat.haystack([
                entry?.name ?? model.name, id, entry?.summary ?? model.description, entry?.family, entry?.languages,
            ]),
            isUnsupported: support.map { !$0.isSupported } ?? false
        )

        let downloadService = downloads
        switch status {
        case .available, .failed:
            item.primaryAction = .init(
                title: status == .available ? "Download" : "Retry",
                icon: "arrow.down.circle",
                role: .primary
            ) { downloadService.download(model) }
        case .inProgress(_, _, let isPaused):
            if isPaused {
                item.onResume = { downloadService.resume(model) }
            } else {
                item.onPause = { downloadService.pause(id) }
            }
            item.onCancel = { downloadService.cancel(id) }
        case .installed:
            if !isSelected, support?.isSupported == true {
                item.primaryAction = .init(title: "Set as Default", icon: "checkmark.circle") {
                    EmbeddingSettingsStore.save(
                        EmbeddingSettings(selectedModelId: id, selectedModelPath: directory?.path))
                }
            }
            if isBuiltIn {
                break
            } else if isManaged, !isRunning {
                item.menuActions.append(.init(
                    title: "Delete Model", icon: "trash", role: .destructive,
                    confirmation: L("This removes \(item.name) from this Mac. You can download it again later.")
                ) {
                    Task {
                        await downloadService.delete(model)
                        if isSelected { EmbeddingSettingsStore.save(.default) }
                    }
                })
            } else if let directory {
                item.menuActions.append(.init(title: "Reveal in Finder", icon: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([directory])
                })
            }
        }
        if status.isActive { item.activity = downloads.downloadActivity[id] }
        return item
    }

    private static func engineName(
        modelId: String,
        support: EmbeddingDetection.RuntimeSupport?,
        family: String?
    ) -> String {
        let modelName = modelId.split(separator: "/").last.map(String.init)
        let engine = LocalRuntimeBackendStore.shared.resolvedEngine(
            for: .embedding,
            modelId: modelId,
            modelName: modelName
        )
        let isTrex = engine == .trex
        let runtimeTag = isTrex ? "TREX" : "MLX"
        let embeddersLabel = isTrex ? "TREX Embedders" : "MLX Embedders"
        switch support {
        case .model2vec: return "Model2Vec (\(runtimeTag))"
        case .transformer(let type): return "\(embeddersLabel) (\(type))"
        case .unsupported: return L("Not supported")
        case nil: return family == "Model2Vec" ? "Model2Vec (\(runtimeTag))" : embeddersLabel
        }
    }
}

/// What the embedding rows need from disk: the bundles found locally, where
/// each curated or published model is installed, and whether Osaurus can run
/// each installed bundle.
private struct DiskState: Sendable {
    var discovered: [MLXModel] = []
    var directories: [String: URL] = [:]
    var support: [URL: EmbeddingDetection.RuntimeSupport] = [:]

    static func read(published: [MLXModel]) -> DiskState {
        var state = DiskState()
        state.discovered = EmbeddingModelCatalog.discoveredModels()
        for entry in EmbeddingModelCatalog.curated {
            if let directory = EmbeddingModelCatalog.installedDirectory(for: entry) {
                state.directories[entry.id] = directory
            }
        }
        for model in published where model.isDownloaded {
            state.directories[model.id] = model.localDirectory
        }
        for directory in Array(state.directories.values) + state.discovered.map(\.localDirectory) {
            state.support[directory] = EmbeddingDetection.runtimeSupport(at: directory)
        }
        return state
    }
}

/// Shown when the saved embedding model differs from the one this launch is
/// running, or when the selected model failed to load at launch.
struct EmbeddingRestartBanner: View {
    @State private var settings = EmbeddingSettingsStore.snapshot()

    var body: some View {
        Group {
            if let error = EmbeddingService.launchError,
                settings.effectiveModelId.caseInsensitiveCompare(error.modelId) == .orderedSame
            {
                SettingsCallout(
                    icon: "exclamationmark.triangle.fill",
                    title: "Search & memory model unavailable",
                    message: error.localizedDescription,
                    tone: .warning
                ) {
                    SettingsButton(.secondary, "Use Built-In Model", size: .compact) {
                        EmbeddingSettingsStore.save(.default)
                    }
                }
            } else if settings.effectiveModelId.caseInsensitiveCompare(EmbeddingService.launchState.requestedModelId)
                != .orderedSame
            {
                SettingsCallout(
                    icon: "arrow.clockwise.circle.fill",
                    title: "Restart to use the new search & memory model",
                    message: restartMessage,
                    tone: .info
                ) {
                    SettingsButton(.primary, "Restart Now", size: .compact) {
                        InstanceActions.relaunch()
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .embeddingSettingsChanged)) { _ in
            settings = EmbeddingSettingsStore.snapshot()
        }
    }

    private var restartMessage: String {
        let next = EmbeddingModelCatalog.displayName(for: settings.effectiveModelId)
        if EmbeddingService.vectorIndexesAvailable {
            return L("Osaurus is still using \(EmbeddingService.modelName). Restart to switch to \(next).")
        }
        return L("Semantic search stays off until Osaurus restarts with \(next).")
    }
}
