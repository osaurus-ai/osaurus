//
//  ModelDownloadService.swift
//  osaurus
//
//  Manages MLX model file downloads, cancellation, deletion, and progress tracking.
//  Extracted from ModelManager to separate download orchestration from catalog management.
//

import Foundation
import OsaurusRepository
import OsaurusSync
import os

private let downloadLog = Logger(subsystem: "com.dinoki.osaurus", category: "ModelDownload")

/// Manages MLX model file downloads, cancellation, deletion, and progress tracking.
@MainActor
final class ModelDownloadService: ObservableObject {
    static let shared = ModelDownloadService()

    /// Detailed metrics for an in-flight download
    struct DownloadMetrics: Equatable {
        let bytesReceived: Int64?
        let totalBytes: Int64?
        let bytesPerSecond: Double?
        let etaSeconds: Double?

        var formattedLine: String? {
            var parts: [String] = []

            if let received = bytesReceived {
                let receivedStr = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
                if let total = totalBytes, total > 0 {
                    let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                    parts.append("\(receivedStr) / \(totalStr)")
                } else {
                    parts.append(receivedStr)
                }
            }

            if let bps = bytesPerSecond {
                let speedStr = ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .file)
                parts.append("\(speedStr)/s")
            }

            if let eta = etaSeconds, eta.isFinite, eta > 0 {
                parts.append("ETA \(Self.formatETA(seconds: eta))")
            }

            guard !parts.isEmpty else { return nil }
            return parts.joined(separator: " • ")
        }

        static func formatETA(seconds: Double) -> String {
            let total = Int(seconds.rounded())
            let hours = total / 3600
            let minutes = (total % 3600) / 60
            let secs = total % 60
            if hours > 0 {
                return String(format: "%d:%02d:%02d", hours, minutes, secs)
            } else {
                return String(format: "%d:%02d", minutes, secs)
            }
        }
    }

    // MARK: - Published Properties

    @Published var downloadStates: [String: DownloadState] = [:]
    @Published var downloadMetrics: [String: DownloadMetrics] = [:]
    /// Repair is a tracked download, including pause/cancel/retry. Keep its
    /// explanation keyed to the model so changing variants cannot move it.
    @Published private(set) var repairMessages: [String: String] = [:]
    /// Where each in-flight download's files come from and what it is doing.
    /// Kept while paused; cleared when the download ends.
    @Published private(set) var downloadActivity: [String: DownloadActivity] = [:]
    private var activityTrackers: [String: DownloadActivityTracker] = [:]
    private var repairingModels: Set<String> = []
    /// Repairs that are really a download picking up where it stopped (the
    /// pending-update marker of an interrupted download), worded as resuming.
    private var resumingModels: Set<String> = []
    private var repairCheckingTokens: Set<UUID> = []
    /// Last download failure surfaced to the UI.
    @Published var downloadAlert: DownloadAlertInfo?

    /// Cached total on-disk size of the installed inventory. Computed off the
    /// main thread by `refreshTotalDownloadedSize(inventoryCandidates:)` (a
    /// recursive filesystem walk) and published here so the header can read
    /// it without blocking the UI. `ModelManager` drives the refresh after
    /// each local-discovery merge, which is also what `.localModelsChanged`
    /// triggers, so the figure always covers the same set the header counts.
    struct DownloadedInventorySize: Equatable, Sendable {
        let modelCount: Int
        let allocatedBytes: Int64
    }
    @Published private(set) var downloadedInventorySize = DownloadedInventorySize(modelCount: 0, allocatedBytes: 0)

    /// Categorised failure info shown in the alert. The `title` describes
    /// the kind of failure, `message` is the human-readable cause, and
    /// `details` is a copyable diagnostic line users can paste into bug
    /// reports. `modelId` names the affected model so surfaces that render
    /// alerts inline (onboarding) can attribute them without parsing
    /// `details`.
    struct DownloadAlertInfo: Equatable, Identifiable {
        let id = UUID()
        let modelId: String
        let title: String
        let message: String
        let details: String
    }

    /// Why a completed download can't run, or nil when it can. Embedding
    /// bundles run on the embedding engine, so they are judged by its
    /// support rules rather than the chat runtime's.
    nonisolated static func postDownloadCompatibilityIssue(for model: MLXModel) -> String? {
        if model.isEmbedding {
            guard case .unsupported(let reason) = EmbeddingDetection.runtimeSupport(at: model.localDirectory)
            else { return nil }
            return "Compatibility preflight: Embedding model not supported. Osaurus can't run it because \(reason)"
        }
        let preflight = ModelCompatibilityDiagnostics.report(
            modelId: model.id,
            modelName: model.name,
            modelTypeHint: model.modelType,
            bundleURL: model.localDirectory,
            externalSource: model.externalSource
        ).preflight
        guard preflight.blocksRuntimeLoad else { return nil }
        return "Compatibility preflight: \(preflight.title). \(preflight.detail)"
    }

    /// Build a categorised alert from a raw error message and the affected
    /// model. Routes well-known patterns (disk, network, gated, etc.) to
    /// friendlier titles. falls back to a generic one.
    private static func makeAlert(
        modelId: String,
        rawError: String,
        stage: String,
        filePath: String? = nil
    ) -> DownloadAlertInfo {
        let lower = rawError.lowercased()
        let isCompatibilityPreflight =
            lower.contains("compatibility preflight")
            || lower.contains("unsupported local model type")
            || lower.contains("speculative decoding")
        let title: String
        let message: String
        if lower.contains("is no longer reachable") {
            title = L("Mac no longer reachable")
            message = rawError
        } else if lower.contains("not enough disk space") || lower.contains("no space") {
            title = L("Not enough disk space")
            message = rawError
        } else if lower.contains("hugging face") || lower.contains("file list") {
            title = L("Repository unavailable")
            message =
                L(
                    "Couldn't reach this model on Hugging Face. The repo may be private, gated, removed, or temporarily unreachable. Adding a Hugging Face token from the Catalog tab helps with gated repos and rate limits."
                )
        } else if lower.hasPrefix("http ") {
            title = L("Repository unavailable")
            message =
                L(
                    "Hugging Face responded with \(rawError). For a gated or private repo, add a Hugging Face access token from the Catalog tab; otherwise try again in a moment."
                )
        } else if lower.contains("offline") || lower.contains("internet connection")
            || lower.contains("network") || lower.contains("timed out")
        {
            title = L("Network error")
            message = rawError
        } else if isCompatibilityPreflight {
            title = L("Model not runnable")
            message = rawError
        } else if lower.contains("size mismatch") {
            title = L("Downloaded file corrupted")
            message =
                L(
                    "A file came back at the wrong size, which usually means the connection was interrupted. Retrying should fix this."
                )
        } else if lower.contains("download incomplete") {
            title = L("Download incomplete")
            message = rawError
        } else if lower.contains("create directory") || lower.contains("couldn't")
            || lower.contains("permission") || lower.contains("read-only")
        {
            title = L("Couldn't save files")
            message = rawError
        } else {
            title = L("Model download failed")
            message = rawError
        }

        var detailParts: [String] = [
            "model=\(modelId)",
            "stage=\(stage)",
        ]
        if let filePath { detailParts.append("file=\(filePath)") }
        detailParts.append("raw=\(rawError)")
        let details = detailParts.joined(separator: " | ")
        return DownloadAlertInfo(modelId: modelId, title: title, message: message, details: details)
    }

    // MARK: - Properties

    /// Shared with `osaurus pull`.
    nonisolated static let downloadFilePatterns: [String] = ModelFilePatterns.download

    /// Filenames excluded from download even when they match a glob pattern.
    nonisolated static let downloadExcludedFiles: Set<String> = ModelFilePatterns.excluded

    /// How a download's file URLs are obtained. `.direct` is the plain
    /// anonymous `huggingface.co/resolve` URL. `.onboardingProxy` resolves
    /// presigned CDN URLs through the Osaurus model download proxy — used only for the
    /// onboarding flow, where the user hasn't had a chance to add their own
    /// HF token yet and anonymous throttling drives drop-off.
    enum DownloadRoute {
        case direct
        case onboardingProxy
    }

    private var activeDownloadTasks: [String: Task<Void, Never>] = [:]
    /// Route chosen when the download started; survives pause/resume so a
    /// paused onboarding download keeps its fast path.
    private var downloadRoutes: [String: DownloadRoute] = [:]
    /// Commit each proxy-routed model was pinned to by its first resolve, so
    /// a mid-download repo update can't mix shards from different revisions.
    private var proxyPinnedCommits: [String: String] = [:]
    /// Models whose proxy route failed; their remaining files silently fall
    /// back to the direct anonymous URL — slow beats failed in onboarding.
    private var proxyDisabledModels: Set<String> = []
    /// Live downloaders keyed by model id, then by remote file path — one
    /// per in-flight file, since several files transfer concurrently.
    private var activeDownloaders: [String: [String: DirectDownloader]] = [:]
    /// The nearby Mac the user picked a model from. Its catalog stands in for
    /// Hugging Face's file list when the Hub can't be reached.
    private var nearbyPicks: [String: NearbySource] = [:]
    /// Per model, the nearby Mac each remote file path is copied from. A file
    /// whose nearby copy fails is dropped from the plan and fetched from the
    /// Hub instead.
    private var nearbyPlans: [String: [String: NearbySource]] = [:]
    /// Models whose file list came from a nearby Mac because the Hub couldn't
    /// be reached; their files have no other source.
    private var nearbyOnlyModels: Set<String> = []
    /// Live nearby copies keyed by model id, then remote file path.
    private var activeNearbyTransfers: [String: [String: Task<Void, Error>]] = [:]
    private var downloadTokens: [String: UUID] = [:]
    private var progressSamples: [String: [(timestamp: TimeInterval, completed: Int64)]] = [:]
    private var lastKnownSpeed: [String: Double] = [:]
    /// Last progress actually published to `downloadStates`/`downloadMetrics`
    /// per model. Per-file delegates each throttle on their own, so a
    /// multi-file download can call `updateDownloadProgress` many times per
    /// second; every write to those `@Published` dictionaries fires
    /// `objectWillChange`, which `ModelManager` forwards and which
    /// re-evaluates the whole model grid on the main thread (app hangs).
    /// Coalesce publishes through `shouldPublishProgress`.
    private var lastPublishedProgress: [String: (time: TimeInterval, fraction: Double)] = [:]
    nonisolated static let progressPublishInterval: TimeInterval = 0.5
    nonisolated static let progressPublishMinDelta: Double = 0.01
    /// Per-model transfer accounting for aggregate progress: bytes from
    /// files already fully on disk (`fileTransferBase`), live per-file byte
    /// counts (`fileTransferProgress`), and the manifest total.
    private var fileTransferProgress: [String: [String: Int64]] = [:]
    private var fileTransferBase: [String: Int64] = [:]
    private var fileTransferTotal: [String: Int64] = [:]
    /// Models whose user-initiated pause is in flight. Transfers sleeping in
    /// a retry backoff have no URLSession task to cancel, so they check this
    /// flag at their next loop iteration instead.
    private var pauseRequestedModels: Set<String> = []
    /// In-memory pause snapshot. Survives a pause within an app session, but
    /// is intentionally not persisted across launches in v1 — `URLSession`
    /// resume data references temporary cache files that don't necessarily
    /// outlive the process. Coarse per-file resume (skip files whose on-disk
    /// size matches the expected size) covers the cross-launch case.
    private var pausedDownloads: [String: PausedSnapshot] = [:]
    private var downloadRevisions: [String: String] = [:]
    private var hasRunTopUp = false

    /// Snapshot captured at the moment the user paused, used by `resume(_:)`
    /// to feed each in-flight file's `cancelByProducingResumeData` blob back
    /// into a fresh `URLSession` download task so the download continues
    /// from the same byte offset.
    private struct PausedSnapshot {
        let resumeDataByFile: [String: Data]
        let revision: String?
    }

    /// Result of one file's transfer inside the download task group.
    private enum FileTransferOutcome {
        case completed
        case paused(path: String, resumeData: Data?)
        case failed(path: String, error: Error)
    }

    private enum ModelDeletionError: Error, LocalizedError, Sendable {
        case unsafeUnload
        case filesystem(String)

        var errorDescription: String? {
            switch self {
            case .unsafeUnload:
                return
                    "Could not safely unload the model before deleting its files. "
                    + "Wait for active generation to finish and try again."
            case .filesystem(let message):
                return "Could not delete model: \(message)"
            }
        }
    }

    init() {
        HuggingFaceAuth.preloadInBackground()
    }

    // MARK: - Download Methods

    /// `nearby` names the Mac the user picked the model from; with nearby
    /// Macs enabled, files any of them shares are copied from it either way.
    func download(_ model: MLXModel, route: DownloadRoute = .direct, nearby: NearbySource? = nil) {
        guard !isActiveDownload(model.id) else { return }
        nearbyPicks[model.id] = nearby
        if FileManager.default.fileExists(
            atPath: model.localDirectory.appendingPathComponent(ModelManifest.pendingUpdateFilename).path
        ) {
            startRepair(model, isResume: true)
            return
        }
        downloadRevisions[model.id] = nil
        repairingModels.remove(model.id)
        resumingModels.remove(model.id)
        repairMessages[model.id] = nil
        downloadRoutes[model.id] = route
        proxyPinnedCommits[model.id] = nil
        proxyDisabledModels.remove(model.id)
        startOrchestration(model: model, resuming: nil)
    }

    func repair(_ model: MLXModel) {
        startRepair(model, isResume: false)
    }

    /// `isResume` is a download picking up after an interruption rather than
    /// a Repair or Update the user asked for: the same checks, worded as
    /// resuming.
    private func startRepair(_ model: MLXModel, isResume: Bool) {
        guard !isActiveDownload(model.id) else { return }
        guard !model.isExternallyOwned else {
            repairMessages[model.id] = L("External models are managed by their original application.")
            return
        }
        downloadRevisions[model.id] = nil
        repairingModels.insert(model.id)
        if isResume {
            resumingModels.insert(model.id)
        } else {
            resumingModels.remove(model.id)
        }
        repairMessages[model.id] = isResume ? L("Checking files already downloaded…") : L("Checking model files…")
        downloadRoutes[model.id] = .direct
        startOrchestration(model: model, resuming: nil)
    }

    /// Resumes a previously paused download, picking up each in-flight file
    /// from its exact byte offset when `URLSession` resume data is available
    /// and falling back to the per-file skip-if-already-on-disk path
    /// otherwise.
    func resume(_ model: MLXModel) {
        let snapshot = pausedDownloads.removeValue(forKey: model.id)
        if FileManager.default.fileExists(
            atPath: model.localDirectory.appendingPathComponent(ModelManifest.pendingUpdateFilename).path
        ), !repairingModels.contains(model.id) {
            // A paused download left its pending-update marker; it resumes
            // with the same checks as Repair but isn't one.
            repairingModels.insert(model.id)
            resumingModels.insert(model.id)
        }
        startOrchestration(model: model, resuming: snapshot)
    }

    private func startOrchestration(model: MLXModel, resuming: PausedSnapshot?) {
        // `model.isDownloaded` is satisfied by config + tokenizer + any single
        // shard so don't short-circuit on it. the per-file size check below
        // is authoritative
        let state = downloadStates[model.id] ?? .notStarted
        if case .downloading = state { return }

        // The in-task preflight uses the missing/replacement bytes, not the
        // whole model estimate. A resumed download or tiny repair must not
        // require enough free space to download every intact shard again.

        activeDownloadTasks[model.id]?.cancel()
        invalidateDownloaders(for: model.id)
        pauseRequestedModels.remove(model.id)
        let token = UUID()
        downloadTokens[model.id] = token

        downloadStates[model.id] = .downloading(progress: 0.0)
        downloadMetrics[model.id] = DownloadMetrics(
            bytesReceived: 0,
            totalBytes: nil,
            bytesPerSecond: nil,
            etaSeconds: nil
        )
        progressSamples[model.id] = []
        lastPublishedProgress[model.id] = nil
        activityTrackers[model.id] = DownloadActivityTracker()
        downloadActivity[model.id] = activityTrackers[model.id]?.activity

        let task = Task { [weak self, resuming] in
            guard let self = self else { return }
            if self.repairingModels.contains(model.id) {
                do {
                    if !self.resumingModels.contains(model.id) {
                        self.repairMessages[model.id] = L("Waiting for the model to finish before repairing…")
                    }
                    try await ModelRuntime.shared.withModelDeletionLease(
                        modelID: model.id,
                        modelName: model.name
                    ) { [self] in
                        let unloaded = await ModelRuntime.shared.unload(name: model.id)
                        guard unloaded,
                            await ModelRuntime.shared.residencyIdentity(named: model.id) == nil
                        else { throw ModelDeletionError.unsafeUnload }
                        await self.runOrchestration(model: model, token: token, resuming: resuming)
                    }
                } catch {
                    self.finalizeOrchestration(
                        modelId: model.id,
                        token: token,
                        finalState: .failed(error: error.localizedDescription),
                        failureStage: "repair-unload"
                    )
                }
            } else {
                await self.runOrchestration(model: model, token: token, resuming: resuming)
            }
        }
        activeDownloadTasks[model.id] = task
    }

    private func runOrchestration(model: MLXModel, token: UUID, resuming: PausedSnapshot?) async {
        guard downloadTokens[model.id] == token, !Task.isCancelled else { return }
        let isRepair = repairingModels.contains(model.id)
        let isResume = resumingModels.contains(model.id)
        defer { repairCheckingTokens.remove(token) }
        if isRepair {
            repairMessages[model.id] = isResume ? L("Checking files already downloaded…") : L("Checking model files…")
        }

        // Create the model directory off the main thread before any other
        // work. `mkdir` on a slow or contended volume otherwise blocks the
        // main thread on the synchronous download-button path.
        do {
            let directory = model.localDirectory
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
            }.value
        } catch {
            await MainActor.run {
                let message = "Failed to create directory: \(error.localizedDescription)"
                self.finalizeOrchestration(
                    modelId: model.id,
                    token: token,
                    finalState: .failed(error: message),
                    failureStage: "create-directory"
                )
            }
            return
        }

        // Proxy route: signing needs the wallet identity, which onboarding
        // normally creates only at completion. On a fresh install
        // `OsaurusIdentity.setup()` is silent (no biometric prompt); the
        // later `configureImplicitDefaults` gates on `exists()` and no-ops.
        // If the identity still isn't available, disable the proxy up
        // front so every file takes the anonymous fallback.
        if await MainActor.run(body: { self.downloadRoutes[model.id] }) == .onboardingProxy {
            // `exists()` is a synchronous keychain query (blocks on
            // securityd's mutex) and `setup()` does key generation plus
            // iCloud keychain writes — keep the whole probe off the main
            // actor, which this orchestration Task otherwise inherits.
            // The probe races a 10s timeout: a wedged securityd or slow
            // attestation must degrade to the anonymous route, never
            // stall the download itself.
            let identityReady = await Self.firstResult(timeoutSeconds: 10, fallback: false) {
                if OsaurusIdentity.exists() { return true }
                _ = try? await OsaurusIdentity.setup()
                return OsaurusIdentity.exists()
            }
            if !identityReady {
                await MainActor.run { _ = self.proxyDisabledModels.insert(model.id) }
            }
        }

        do {
            // A model picked from a nearby Mac still comes from the Hub's file
            // list when the Hub answers, so every file is checked against the
            // Hub's digests. Only when it can't be reached does the host's own
            // catalog stand in.
            var nearbyOnlyOffer: NearbyOffer?
            let files: [HuggingFaceService.MatchedFile]
            do {
                files = try await HuggingFaceService.shared.fetchDownloadFiles(
                    repoId: model.id,
                    patterns: Self.downloadFilePatterns,
                    excludedFiles: Self.downloadExcludedFiles,
                    revision: resuming?.revision
                )
            } catch {
                guard !(error is CancellationError), !Task.isCancelled, let offer = nearbyManifestOffer(for: model)
                else { throw error }
                nearbyOnlyOffer = offer
                files = Self.matchedFiles(from: offer.model)
                guard !files.isEmpty else { throw error }
            }
            if nearbyOnlyOffer != nil {
                nearbyOnlyModels.insert(model.id)
            } else {
                nearbyOnlyModels.remove(model.id)
            }
            downloadRevisions[model.id] = files.first?.revision

            // Inspect the same immutable revision as the weights, before transfer.
            if let manifestFile = files.first(where: { $0.path == ModelManifest.filename }) {
                guard manifestFile.size <= ModelManifest.maximumBytes else {
                    throw ModelManifest.invalid("The file exceeds 64 KiB.")
                }
                if let nearbyOnlyOffer {
                    try await checkNearbyManifest(manifestFile, from: nearbyOnlyOffer)
                }
            }
            if nearbyOnlyOffer == nil, let manifestFile = files.first(where: { $0.path == ModelManifest.filename }) {
                let snapshot = try await HuggingFaceService.shared.fetchModelManifest(
                    repoId: model.id,
                    revision: manifestFile.revision
                )
                guard let manifest = snapshot.manifest else {
                    throw ModelManifest.invalid("The pinned repository lists osaurus.json but it could not be fetched.")
                }
                if let failure = manifest.compatibilityFailure(hostVersion: ModelManifest.hostVersion) { throw failure }
            }

            let verifiesPublisherRevision = files.contains { $0.path == ModelManifest.filename }
            let totalBytes = files.reduce(Int64(0)) { $0 + $1.size }
            let directory = model.localDirectory
            let hasObsoleteManifest =
                isRepair && !verifiesPublisherRevision
                && ModelManifest.read(at: directory) != .absent
            // Hashing an installed multi-GB bundle must remain cancellable
            // and must never run on MainActor.
            if isRepair { repairCheckingTokens.insert(token) }
            let service = self
            let verifyContents = isRepair || verifiesPublisherRevision
            if verifyContents {
                updateActivity(model.id, token: token) { $0.setStage(.checkingFiles(done: 0, total: files.count)) }
            }
            let scan = Task.detached(priority: .utility) {
                try Self.filesNeedingDownload(
                    files,
                    under: directory,
                    verifyContents: verifyContents
                ) { path, index in
                    guard verifyContents else { return }
                    Task { @MainActor in
                        guard service.downloadTokens[model.id] == token,
                            service.repairCheckingTokens.contains(token) || !isRepair
                        else { return }
                        service.updateActivity(model.id, token: token) { tracker in
                            guard case .checkingFiles = tracker.stage else { return }
                            tracker.setStage(.checkingFiles(done: index - 1, total: files.count))
                        }
                        guard isRepair else { return }
                        service.repairMessages[model.id] =
                            isResume
                            ? L("Resuming: checking files already downloaded (\(index)/\(files.count))…")
                            : L("Checking \(path) (\(index)/\(files.count))…")
                    }
                }
            }
            let filesToDownload = try await withTaskCancellationHandler {
                try await scan.value
            } onCancel: {
                scan.cancel()
            }
            repairCheckingTokens.remove(token)
            try Task.checkCancellation()
            guard self.downloadTokens[model.id] == token else { return }
            let completedFileBytes = totalBytes - filesToDownload.reduce(Int64(0)) { $0 + $1.size }
            if isRepair {
                repairMessages[model.id] = Self.repairScanMessage(
                    remaining: filesToDownload.count,
                    isResume: isResume,
                    nearbyOnlyHost: nearbyOnlyOffer?.hostName
                )
            }

            // Preflight disk-space check. Runs on the filesystem that hosts
            // `model.localDirectory` — which may be an external drive when
            // the user has pointed `DirectoryPickerService` at one — so we
            // can't assume boot-volume capacity. If the query itself fails
            // we proceed with the download; a stale estimate is worse than
            // none, and the ordinary write-path error handling still fires.
            let bytesToDownload = totalBytes - completedFileBytes
            if bytesToDownload > 0,
                let freeBytes = Self.freeBytesOnVolume(containing: model.localDirectory),
                let refusal = Self.storageRefusalMessage(
                    neededBytes: bytesToDownload,
                    freeBytes: freeBytes
                )
            {
                await MainActor.run {
                    self.finalizeOrchestration(
                        modelId: model.id,
                        token: token,
                        finalState: .failed(error: refusal),
                        failureStage: "preflight-in-task"
                    )
                }
                return
            }

            await MainActor.run {
                guard self.downloadTokens[model.id] == token else { return }
                self.fileTransferBase[model.id] = completedFileBytes
                self.fileTransferProgress[model.id] = [:]
                self.fileTransferTotal[model.id] = totalBytes
                let fraction = totalBytes > 0 ? Double(completedFileBytes) / Double(totalBytes) : 0
                self.downloadStates[model.id] = .downloading(progress: fraction)
                self.downloadMetrics[model.id] = DownloadMetrics(
                    bytesReceived: completedFileBytes > 0 ? completedFileBytes : 0,
                    totalBytes: totalBytes,
                    bytesPerSecond: nil,
                    etaSeconds: nil
                )
            }

            // A partial update must never advertise the new revision or load a
            // mixture of old and new files. Keep a persistent marker on failure,
            // pause or cancellation; Repair verifies all files before clearing it.
            let pendingUpdate = directory.appendingPathComponent(ModelManifest.pendingUpdateFilename)
            if !filesToDownload.isEmpty || hasObsoleteManifest {
                try Data((files.first?.revision ?? "").utf8).write(to: pendingUpdate, options: .atomic)
            }
            let transferFiles = filesToDownload.filter { $0.path != ModelManifest.filename }
            let plan = nearbyPlan(for: model, files: filesToDownload, nearbyOnly: nearbyOnlyOffer)
            nearbyPlans[model.id] = plan.sources
            updateActivity(model.id, token: token) { tracker in
                tracker.plan(plan.routes(for: filesToDownload.map(\.path)), fallbacks: plan.fallbacks)
            }
            if !plan.fallbacks.isEmpty {
                downloadLog.info(
                    "\(model.id, privacy: .public): \(plan.fallbacks.count, privacy: .public) fallback reason(s); \(plan.sources.count, privacy: .public) of \(filesToDownload.count, privacy: .public) file(s) from nearby Macs"
                )
            }

            // Transfer up to three files at once. Per-connection
            // throughput to the Hugging Face CDN is the bottleneck on
            // most links, and the multi-shard repos are the ones users
            // wait on. Completion order stops mattering — the manifest
            // check below is authoritative.
            let maxConcurrentFiles = 3
            var pausedFiles: [(path: String, resumeData: Data?)] = []
            var firstFailure: (path: String, error: Error)? = nil

            await withTaskGroup(of: FileTransferOutcome.self) { group in
                var nextIndex = 0
                var stopScheduling = false

                while nextIndex < min(maxConcurrentFiles, transferFiles.count) {
                    let file = transferFiles[nextIndex]
                    nextIndex += 1
                    let resumeData = resuming?.resumeDataByFile[file.path]
                    group.addTask {
                        await self.transferFile(
                            file,
                            model: model,
                            token: token,
                            resumeData: resumeData
                        )
                    }
                }

                while let outcome = await group.next() {
                    switch outcome {
                    case .completed:
                        break
                    case .paused(let path, let resumeData):
                        pausedFiles.append((path, resumeData))
                        stopScheduling = true
                    case .failed(let path, let error):
                        stopScheduling = true
                        if firstFailure == nil, !(error is CancellationError) {
                            firstFailure = (path, error)
                            // Abort the sister transfers promptly; they
                            // surface as cancellations, which the
                            // aggregation above ignores.
                            await MainActor.run {
                                guard self.downloadTokens[model.id] == token else { return }
                                self.invalidateDownloaders(for: model.id)
                            }
                        }
                    }
                    if !stopScheduling, nextIndex < transferFiles.count {
                        let file = transferFiles[nextIndex]
                        nextIndex += 1
                        let resumeData = resuming?.resumeDataByFile[file.path]
                        group.addTask {
                            await self.transferFile(
                                file,
                                model: model,
                                token: token,
                                resumeData: resumeData
                            )
                        }
                    }
                }
            }

            try Task.checkCancellation()

            if !pausedFiles.isEmpty {
                var resumeDataByFile: [String: Data] = [:]
                for paused in pausedFiles {
                    if let data = paused.resumeData {
                        resumeDataByFile[paused.path] = data
                    }
                }
                await MainActor.run {
                    self.commitPause(
                        modelId: model.id,
                        token: token,
                        resumeDataByFile: resumeDataByFile
                    )
                }
                return
            }

            if let firstFailure {
                await MainActor.run {
                    self.finalizeOrchestration(
                        modelId: model.id,
                        token: token,
                        finalState: .failed(
                            error: firstFailure.error.localizedDescription
                        ),
                        failureStage: "file-transfer",
                        failureFilePath: firstFailure.path
                    )
                }
                return
            }

            updateActivity(model.id, token: token) { $0.setStage(.finalizing) }

            // Commit the publisher manifest only after every other file succeeds.
            if let manifestFile = filesToDownload.first(where: { $0.path == ModelManifest.filename }) {
                switch await transferFile(
                    manifestFile,
                    model: model,
                    token: token,
                    resumeData: resuming?.resumeDataByFile[manifestFile.path]
                ) {
                case .completed: break
                case .failed(_, let error): throw error
                case .paused(let path, let data):
                    commitPause(modelId: model.id, token: token, resumeDataByFile: data.map { [path: $0] } ?? [:])
                    return
                }
            }
            try Task.checkCancellation()

            // Manifest driven completion check. `model.isDownloaded` only
            // looks for config + tokenizer + ≥1 shard on disc so a
            // multi shard download with a silently skipped file would
            // still pass that test. Verify every manifest entry is on
            // disk at its expected size and report which are missing
            // Detached: this orchestration Task inherits the service's
            // main-actor isolation, and the check below stats every
            // manifest entry (containment probes + size read per file) —
            // dozens of disk touches that have stalled main on slow
            // volumes when run inline.
            let missing: [String] = await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                return files.compactMap { file in
                    guard
                        let dest = HuggingFaceService.destinationURL(
                            forRemotePath: file.path,
                            under: model.localDirectory
                        )
                    else {
                        return file.path
                    }
                    let attrs = try? fm.attributesOfItem(atPath: dest.path)
                    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    return size == file.size ? nil : file.path
                }
            }.value
            try Task.checkCancellation()
            guard downloadTokens[model.id] == token else { return }
            let isComplete = missing.isEmpty
            let removedObsoleteManifest =
                isComplete
                ? try ModelManifest.removeObsoleteManifest(
                    at: directory,
                    advertised: verifiesPublisherRevision,
                    explicitRepair: isRepair
                )
                : false
            let finalState: DownloadState
            if isComplete {
                if FileManager.default.fileExists(atPath: pendingUpdate.path) {
                    try FileManager.default.removeItem(at: pendingUpdate)
                }
                NearbyCopyMarker.record(in: directory, hostName: nearbyOnlyOffer?.hostName)
                finalState = .completed
            } else if missing.count == 1 {
                finalState = .failed(
                    error: "Download incomplete: \(missing[0]) is missing or has wrong size"
                )
            } else {
                finalState = .failed(
                    error:
                        "Download incomplete: \(missing.count) of \(files.count) files are missing or have wrong size"
                )
            }
            // Also detached: the check reads config/tokenizer files out of
            // the bundle it diagnoses.
            let compatibilityIssue: String? =
                isComplete
                ? await Task.detached(priority: .userInitiated) {
                    Self.postDownloadCompatibilityIssue(for: model)
                }.value
                : nil
            await MainActor.run {
                let didFinalize = self.finalizeOrchestration(
                    modelId: model.id,
                    token: token,
                    finalState: finalState,
                    failureStage: "completion-check",
                    failureFilePath: missing.first
                )
                if didFinalize && isComplete {
                    if isResume {
                        self.repairMessages[model.id] = nil
                    } else if isRepair, removedObsoleteManifest {
                        self.repairMessages[model.id] = L("Repair complete. Removed obsolete osaurus.json.")
                    } else if isRepair {
                        self.repairMessages[model.id] =
                            filesToDownload.isEmpty
                            ? (nearbyOnlyOffer.map {
                                L("All model files match \($0.hostName)'s copy. No repair was needed.")
                            }
                                ?? L("All model files match Hugging Face. No repair was needed."))
                            : L("Repair complete. Restored \(filesToDownload.count) file(s).")
                    }
                    if let compatibilityIssue {
                        self.downloadAlert = Self.makeAlert(
                            modelId: model.id,
                            rawError: compatibilityIssue,
                            stage: "compatibility-preflight"
                        )
                        ModelManager.invalidateLocalModelsCache()
                        NotificationCenter.default.post(name: .localModelsChanged, object: nil)
                        return
                    }
                    NotificationService.shared.postModelReady(
                        modelId: model.id,
                        modelName: model.name
                    )
                    // KPI: a curated-catalog model finished downloading.
                    // The id is from the catalog, so it is safe to send.
                    FeatureTelemetry.modelDownloaded(
                        model: model.id,
                        parameterCount: model.parameterCount,
                        quantization: model.quantization,
                        isVLM: model.isVLM
                    )
                    ModelManager.invalidateLocalModelsCache()
                    NotificationCenter.default.post(name: .localModelsChanged, object: nil)
                }
            }
        } catch is CancellationError {
            await MainActor.run {
                self.finalizeOrchestration(
                    modelId: model.id,
                    token: token,
                    finalState: .notStarted
                )
            }
        } catch {
            await MainActor.run {
                self.finalizeOrchestration(
                    modelId: model.id,
                    token: token,
                    finalState: .failed(error: error.localizedDescription),
                    failureStage: "orchestration"
                )
            }
        }
    }

    nonisolated static func filesNeedingDownload(
        _ files: [HuggingFaceService.MatchedFile],
        under directory: URL,
        verifyContents: Bool,
        onChecking: @Sendable (String, Int) -> Void = { _, _ in }
    ) throws -> [HuggingFaceService.MatchedFile] {
        var missing: [HuggingFaceService.MatchedFile] = []
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            onChecking(file.path, index + 1)
            guard let destination = HuggingFaceService.destinationURL(forRemotePath: file.path, under: directory)
            else { throw CocoaError(.fileWriteInvalidFileName) }
            guard FileManager.default.fileExists(atPath: destination.path) else {
                missing.append(file)
                continue
            }
            if try !ModelFileIntegrity.matches(
                destination,
                size: file.size,
                digest: verifyContents ? file.digest : nil
            ) {
                missing.append(file)
            }
        }
        return missing
    }

    /// Downloads one manifest file, retrying transient failures. Runs as a
    /// task-group child; being a method on this `@MainActor` service keeps
    /// every touch of the shared accounting state serialized.
    private func transferFile(
        _ file: HuggingFaceService.MatchedFile,
        model: MLXModel,
        token: UUID,
        resumeData: Data?
    ) async -> FileTransferOutcome {
        guard downloadTokens[model.id] == token, !Task.isCancelled else {
            return .failed(path: file.path, error: CancellationError())
        }
        guard
            let destination = HuggingFaceService.destinationURL(
                forRemotePath: file.path,
                under: model.localDirectory
            ),
            let directURL = Self.resolveURL(repoId: model.id, path: file.path, revision: file.revision ?? "main")
        else {
            // Unresolvable path: skip; the manifest completion check reports it.
            return .completed
        }

        if let source = nearbyPlans[model.id]?[file.path] {
            let outcome = await transferFromNearby(file, source: source, to: destination, model: model, token: token)
            guard case .failed(_, let error) = outcome,
                !(error is CancellationError),
                !nearbyOnlyModels.contains(model.id),
                downloadTokens[model.id] == token
            else { return outcome }
            nearbyPlans[model.id]?[file.path] = nil
            updateActivity(model.id, token: token) { tracker in
                tracker.setRoute(file.path, .internet)
                tracker.addFallback(.transferFailed(host: source.hostName, message: error.localizedDescription))
            }
            downloadLog.notice(
                "Nearby copy of \(file.path, privacy: .public) from \(source.hostName, privacy: .public) failed, using Hugging Face: \(error.localizedDescription, privacy: .public)"
            )
        }

        let downloader = DirectDownloader()
        activeDownloaders[model.id, default: [:]][file.path] = downloader
        updateActivity(model.id, token: token) { $0.setFileStage(file.path, .transferring) }
        defer {
            // A cancelled run can finish unwinding after a retry has started.
            // Its cleanup must not remove the new transfer's cancellation handle.
            if downloadTokens[model.id] == token {
                activeDownloaders[model.id]?[file.path] = nil
            }
            updateActivity(model.id, token: token) { $0.finishFile(file.path) }
            downloader.invalidate()
        }

        let onProgress: @Sendable (Int64, Int64) -> Void = { [weak self] bytesWritten, _ in
            Task { @MainActor [weak self] in
                self?.recordFileProgress(
                    modelId: model.id,
                    token: token,
                    path: file.path,
                    bytes: bytesWritten
                )
            }
        }
        let onVerifying: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateActivity(model.id, token: token) { $0.setFileStage(file.path, .verifying) }
            }
        }

        var attempt = 1
        var resumeDataForAttempt = resumeData
        while true {
            if pauseRequestedModels.contains(model.id) {
                return .paused(path: file.path, resumeData: resumeDataForAttempt)
            }
            guard downloadTokens[model.id] == token else {
                return .failed(path: file.path, error: CancellationError())
            }
            let proxyRoute =
                downloadRoutes[model.id] == .onboardingProxy
                && !proxyDisabledModels.contains(model.id)
            var downloadURL = directURL
            // Resume data continues the previous attempt's URL, so a fresh
            // resolve is only needed when starting the file from scratch.
            if proxyRoute, resumeDataForAttempt == nil {
                // Same orphaning timeout as the identity probe: the signing
                // step reads the master key, and a keychain wedged behind a
                // pending ACL dialog must degrade to the anonymous URL, not
                // freeze the transfer.
                let revision = file.revision ?? proxyPinnedCommits[model.id] ?? "main"
                let repoId = model.id
                let filePath = file.path
                if let resolved = await Self.firstResult(
                    timeoutSeconds: 15,
                    fallback: nil,
                    operation: {
                        await OnboardingModelsProxy.shared.resolve(
                            repoId: repoId,
                            revision: revision,
                            path: filePath
                        )
                    }
                ) {
                    downloadURL = resolved.url
                    if proxyPinnedCommits[model.id] == nil, let commit = resolved.commit {
                        proxyPinnedCommits[model.id] = commit
                    }
                } else {
                    proxyDisabledModels.insert(model.id)
                }
            }
            let nearbyPartURL = NearbyFileDownloader.partURL(for: destination)
            updateActivity(model.id, token: token) { $0.setFileStage(file.path, .transferring) }
            do {
                try await downloader.download(
                    from: downloadURL,
                    to: destination,
                    expectedSize: file.size,
                    expectedDigest: file.digest,
                    resumeData: resumeDataForAttempt,
                    seed: nearbyPartURL,
                    onVerifying: onVerifying,
                    onProgress: onProgress
                )
                finishFileTransfer(modelId: model.id, token: token, path: file.path, size: file.size)
                // Leftover nearby partial cleanup is filesystem I/O; keep it
                // off MainActor so a busy disk can't hang the UI.
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: nearbyPartURL)
                }
                return .completed
            } catch let pauseInfo as DirectDownloader.PauseInfo {
                notePausedFileBytes(
                    modelId: model.id,
                    token: token,
                    path: file.path,
                    bytes: pauseInfo.bytesDownloaded
                )
                return .paused(path: file.path, resumeData: pauseInfo.resumeData)
            } catch {
                // A failed attempt's URLSession temp file is gone; any retry
                // restarts this file from byte zero.
                resumeDataForAttempt = nil
                // Presigned proxy URLs expire after hours; a CDN 403 on the
                // proxy route just means "re-resolve on the next attempt",
                // not a real failure.
                let isExpiredProxyURL =
                    proxyRoute
                    && (error as? DirectDownloader.HTTPStatusError)?.statusCode == 403
                guard
                    attempt < Self.maxTransferAttempts,
                    isExpiredProxyURL || Self.isRetryableTransferError(error)
                else {
                    // The proxy is an accelerator, not a gatekeeper: never
                    // surface a proxy-routed failure. Disable the proxy for
                    // this model and restart the file on the plain anonymous
                    // HF URL with a fresh retry budget.
                    if proxyRoute {
                        proxyDisabledModels.insert(model.id)
                        attempt = 1
                        continue
                    }
                    return .failed(path: file.path, error: error)
                }
                let delay = Self.transferRetryDelay(attempt: attempt, error: error)
                attempt += 1
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    return .failed(path: file.path, error: CancellationError())
                }
            }
        }
    }

    /// What Repair (or a resumed download) says once it knows which files
    /// still need fetching.
    nonisolated static func repairScanMessage(remaining: Int, isResume: Bool, nearbyOnlyHost: String?) -> String {
        if isResume {
            return remaining == 0
                ? L("Every file is already downloaded. Finishing…")
                : L("Downloading \(remaining) remaining file(s)…")
        }
        if remaining == 0 {
            return nearbyOnlyHost.map { L("All model files match \($0)'s copy.") }
                ?? L("All model files match Hugging Face.")
        }
        return L("Restoring \(remaining) model file(s)…")
    }

    // MARK: - Download activity

    /// Applies `change` to `modelId`'s activity for the current run and
    /// publishes the result when it differs.
    private func updateActivity(
        _ modelId: String,
        token: UUID,
        _ change: (inout DownloadActivityTracker) -> Void
    ) {
        guard downloadTokens[modelId] == token, var tracker = activityTrackers[modelId] else { return }
        change(&tracker)
        activityTrackers[modelId] = tracker
        let activity = tracker.activity
        if downloadActivity[modelId] != activity { downloadActivity[modelId] = activity }
    }

    private func clearActivity(_ modelId: String) {
        activityTrackers[modelId] = nil
        if downloadActivity[modelId] != nil { downloadActivity[modelId] = nil }
    }

    // MARK: - Nearby Macs

    /// The offer the user picked `model` from, if its host still shares it.
    private func nearbyManifestOffer(for model: MLXModel) -> NearbyOffer? {
        guard let pick = nearbyPicks[model.id] else { return nil }
        let offers = ModelShareService.shared.offers(repoId: model.id, format: ModelShareKind.language.format)
            .filter { $0.hostId == pick.hostId }
        return offers.first { $0.model.id == pick.itemId } ?? offers.first
    }

    /// A host's file list in the shape of the Hub's, limited to what a Hub
    /// download would fetch. Each digest is the host's SHA-256.
    nonisolated static func matchedFiles(from model: NearbyModel) -> [HuggingFaceService.MatchedFile] {
        model.files.compactMap { file in
            let name = (file.path as NSString).lastPathComponent
            guard HuggingFaceService.normalizedRemoteFilePath(file.path) != nil,
                !downloadExcludedFiles.contains(name),
                downloadFilePatterns.contains(where: { fnmatch($0, name, 0) == 0 })
            else { return nil }
            return HuggingFaceService.MatchedFile(
                path: file.path,
                size: Int64(file.size),
                digest: .sha256(file.sha256),
                revision: model.revision
            )
        }
    }

    private func nearbyPlan(
        for model: MLXModel,
        files: [HuggingFaceService.MatchedFile],
        nearbyOnly: NearbyOffer?
    ) -> NearbyPlan {
        Self.nearbyPlan(
            files: files,
            nearbyOnly: nearbyOnly,
            pick: nearbyPicks[model.id],
            offers: { ModelShareService.shared.offers(repoId: model.id, format: ModelShareKind.language.format) }
        )
    }

    /// The plan for a download whose user may have picked a nearby Mac:
    /// a nearby-only file list comes entirely from its host, and a pick that
    /// can't be honored at all says why.
    static func nearbyPlan(
        files: [HuggingFaceService.MatchedFile],
        nearbyOnly: NearbyOffer?,
        pick: NearbySource?,
        offers: () -> [NearbyOffer]
    ) -> NearbyPlan {
        let service = ModelShareService.shared
        let paths = files.map(\.path)
        guard service.configuration.useNearbyMacs, service.node != nil else {
            return pick == nil ? NearbyPlan() : .allFromHub(paths, reason: .nearbyOff)
        }
        if let nearbyOnly {
            return NearbyPlan(
                sources: Dictionary(files.map { ($0.path, nearbyOnly.source) }, uniquingKeysWith: { first, _ in first })
            )
        }
        let available = offers()
        if available.isEmpty, let pick {
            return .allFromHub(paths, reason: .hostGone(host: pick.hostName))
        }
        return nearbyPlan(files: files, offers: available, preferredHostId: pick?.hostId)
    }

    /// Which nearby Mac each file comes from. A file qualifies only when a
    /// host lists it at the same path and size and, for files the Hub gives a
    /// SHA-256, with that digest; other files come from the Hub, each with
    /// the reason the preferred (or first) host couldn't supply it. The
    /// picked host goes first, then files spread across hosts.
    nonisolated static func nearbyPlan(
        files: [HuggingFaceService.MatchedFile],
        offers: [NearbyOffer],
        preferredHostId: String?
    ) -> NearbyPlan {
        var plan = NearbyPlan()
        guard !offers.isEmpty else { return plan }
        let blamed = offers.first { $0.hostId == preferredHostId } ?? offers[0]
        var load: [String: Int] = [:]
        func fallBack(_ reason: DownloadActivity.Reason) {
            if let index = plan.fallbacks.firstIndex(where: { $0.reason == reason }) {
                plan.fallbacks[index].fileCount += 1
            } else {
                plan.fallbacks.append(.init(fileCount: 1, reason: reason))
            }
        }
        for file in files {
            guard let digest = file.digest else {
                fallBack(.noChecksum)
                continue
            }
            let candidates = offers.filter { offer in
                offer.model.files.contains { offered in
                    guard offered.path == file.path, Int64(offered.size) == file.size else { return false }
                    if case .sha256(let expected) = digest {
                        return offered.sha256.caseInsensitiveCompare(expected) == .orderedSame
                    }
                    return true
                }
            }
            let pick = candidates.min { a, b in
                let (pa, pb) = (a.hostId == preferredHostId, b.hostId == preferredHostId)
                if pa != pb { return pa }
                return load[a.hostId, default: 0] < load[b.hostId, default: 0]
            }
            guard let pick else {
                let listed = blamed.model.files.contains { $0.path == file.path }
                fallBack(listed ? .hostCopyDiffers(host: blamed.hostName) : .hostLacksFile(host: blamed.hostName))
                continue
            }
            plan.sources[file.path] = pick.source
            load[pick.hostId, default: 0] += 1
        }
        return plan
    }

    /// Reads a nearby-only model's `osaurus.json` from the host before any
    /// weights move, as the Hub path does.
    private func checkNearbyManifest(_ file: HuggingFaceService.MatchedFile, from offer: NearbyOffer) async throws {
        guard let node = ModelShareService.shared.node else { throw NearbyTransferError.notRunning }
        guard let digest = file.digest else { throw ModelManifest.invalid("The nearby Mac listed no checksum.") }
        let probe = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-nearby-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(ModelManifest.filename)
        defer { try? FileManager.default.removeItem(at: probe.deletingLastPathComponent()) }
        try await NearbyFileDownloader.download(
            node: node,
            source: offer.source,
            path: file.path,
            size: file.size,
            digest: digest,
            to: probe
        ) { _ in }
        let manifest = try ModelManifest.decode(Data(contentsOf: probe))
        if let failure = manifest.compatibilityFailure(hostVersion: ModelManifest.hostVersion) { throw failure }
    }

    /// Copies one file from a nearby Mac. Pause stops the copy and keeps its
    /// partial file for the next attempt.
    private func transferFromNearby(
        _ file: HuggingFaceService.MatchedFile,
        source: NearbySource,
        to destination: URL,
        model: MLXModel,
        token: UUID
    ) async -> FileTransferOutcome {
        guard let node = ModelShareService.shared.node, let digest = file.digest else {
            return .failed(path: file.path, error: NearbyTransferError.notRunning)
        }
        if pauseRequestedModels.contains(model.id) { return .paused(path: file.path, resumeData: nil) }
        let modelId = model.id
        let path = file.path
        let size = file.size
        let hostName = source.hostName
        let task = Task.detached {
            try await NearbyFileDownloader.download(
                node: node,
                source: source,
                path: path,
                size: size,
                digest: digest,
                to: destination,
                onState: { [weak self] state in
                    Task { @MainActor [weak self] in
                        self?.updateActivity(modelId, token: token) {
                            $0.setFileStage(path, DownloadActivityTracker.FileStage(state, host: hostName))
                        }
                    }
                },
                onProgress: { [weak self] bytes in
                    Task { @MainActor [weak self] in
                        self?.recordFileProgress(modelId: modelId, token: token, path: path, bytes: bytes)
                    }
                }
            )
        }
        activeNearbyTransfers[modelId, default: [:]][path] = task
        defer {
            if downloadTokens[modelId] == token { activeNearbyTransfers[modelId]?[path] = nil }
        }
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            finishFileTransfer(modelId: modelId, token: token, path: path, size: size)
            updateActivity(modelId, token: token) { $0.finishFile(path) }
            return .completed
        } catch {
            if pauseRequestedModels.contains(modelId) {
                notePausedFileBytes(
                    modelId: modelId,
                    token: token,
                    path: path,
                    bytes: NearbyFileDownloader.resumableBytes(for: destination)
                )
                return .paused(path: path, resumeData: nil)
            }
            return .failed(path: path, error: error)
        }
    }

    /// Record live byte progress for one in-flight file and republish the
    /// model's aggregate progress.
    private func recordFileProgress(modelId: String, token: UUID, path: String, bytes: Int64) {
        guard downloadTokens[modelId] == token else { return }
        fileTransferProgress[modelId, default: [:]][path] = bytes
        guard !pauseRequestedModels.contains(modelId) else { return }
        publishAggregateProgress(modelId: modelId, token: token)
    }

    /// Freeze a paused file's byte count without republishing `.downloading`
    /// state — `commitPause` reads it for the final paused metrics.
    private func notePausedFileBytes(modelId: String, token: UUID, path: String, bytes: Int64) {
        guard downloadTokens[modelId] == token else { return }
        fileTransferProgress[modelId, default: [:]][path] = bytes
    }

    /// Fold a finished file into the completed-bytes base.
    private func finishFileTransfer(modelId: String, token: UUID, path: String, size: Int64) {
        guard downloadTokens[modelId] == token else { return }
        fileTransferProgress[modelId]?[path] = nil
        fileTransferBase[modelId, default: 0] += size
        guard !pauseRequestedModels.contains(modelId) else { return }
        publishAggregateProgress(modelId: modelId, token: token)
    }

    private func publishAggregateProgress(modelId: String, token: UUID) {
        let completed =
            (fileTransferBase[modelId] ?? 0)
            + (fileTransferProgress[modelId]?.values.reduce(0, +) ?? 0)
        updateDownloadProgress(
            modelId: modelId,
            token: token,
            completedBytes: completed,
            totalBytes: fileTransferTotal[modelId] ?? 0
        )
    }

    private func invalidateDownloaders(for modelId: String) {
        activeDownloaders[modelId]?.values.forEach { $0.invalidate() }
        activeDownloaders[modelId] = nil
        activeNearbyTransfers[modelId]?.values.forEach { $0.cancel() }
        activeNearbyTransfers[modelId] = nil
    }

    /// Token-guarded transition from `.downloading` → `.paused`. Freezes
    /// `downloadMetrics` (clears speed/ETA, keeps received/total bytes so
    /// the user still sees "X / Y"), drops the live downloaders/task, and
    /// stashes each in-flight file's resume-data blob so a later
    /// `resume(_:)` can hand them to fresh `URLSessionDownloadTask`s.
    private func commitPause(
        modelId: String,
        token: UUID,
        resumeDataByFile: [String: Data]
    ) {
        guard downloadTokens[modelId] == token else { return }
        let total = fileTransferTotal[modelId] ?? downloadMetrics[modelId]?.totalBytes ?? 0
        let completed =
            (fileTransferBase[modelId] ?? 0)
            + (fileTransferProgress[modelId]?.values.reduce(0, +) ?? 0)
        let fraction =
            total > 0
            ? min(1.0, max(0.0, Double(completed) / Double(total)))
            : 0
        downloadStates[modelId] = .paused(progress: fraction)
        downloadMetrics[modelId] = DownloadMetrics(
            bytesReceived: completed,
            totalBytes: total > 0 ? total : nil,
            bytesPerSecond: nil,
            etaSeconds: nil
        )
        progressSamples[modelId] = []
        lastKnownSpeed[modelId] = nil
        lastPublishedProgress[modelId] = nil
        fileTransferProgress[modelId] = nil
        fileTransferBase[modelId] = nil
        fileTransferTotal[modelId] = nil
        pauseRequestedModels.remove(modelId)
        pausedDownloads[modelId] = PausedSnapshot(
            resumeDataByFile: resumeDataByFile,
            revision: downloadRevisions[modelId]
        )
        invalidateDownloaders(for: modelId)
        activeDownloadTasks[modelId] = nil
    }

    /// Suspends the in-flight download for `modelId` and transitions state to
    /// `.paused`. When there's an active `URLSessionDownloadTask` the
    /// downloader's pause path produces resume data so a later `resume(_:)`
    /// continues from the same byte offset. In the rare between-files
    /// window with no in-flight task, falls back to a coarse pause that
    /// relies on the per-file skip path to make the eventual resume cheap.
    func pause(_ modelId: String) {
        guard case .downloading(let progress) = downloadStates[modelId] else { return }

        let downloaders = activeDownloaders[modelId] ?? [:]
        let nearby = activeNearbyTransfers[modelId] ?? [:]
        if !downloaders.isEmpty || !nearby.isEmpty {
            // Flag first: transfers waiting in a retry backoff have no live
            // URLSession task for `pause()` to cancel, and pick the flag up
            // at their next loop iteration instead.
            pauseRequestedModels.insert(modelId)
            for downloader in downloaders.values {
                downloader.pause()
            }
            // A nearby copy keeps its partial file; resume continues it.
            nearby.values.forEach { $0.cancel() }
            return
        }

        // Coarse fallback: no live URLSession task to capture resume data
        // from. Tear down the orchestration, freeze metrics, and stash an
        // empty pause snapshot so resume() takes the orchestration-restart
        // path with per-file skip-if-on-disk-size-matches resume.
        releaseOrchestrationResources(for: modelId)
        downloadTokens[modelId] = nil
        progressSamples[modelId] = nil
        lastKnownSpeed[modelId] = nil
        lastPublishedProgress[modelId] = nil
        fileTransferProgress[modelId] = nil
        fileTransferBase[modelId] = nil
        fileTransferTotal[modelId] = nil
        pauseRequestedModels.remove(modelId)
        if let metrics = downloadMetrics[modelId] {
            downloadMetrics[modelId] = DownloadMetrics(
                bytesReceived: metrics.bytesReceived,
                totalBytes: metrics.totalBytes,
                bytesPerSecond: nil,
                etaSeconds: nil
            )
        }
        pausedDownloads[modelId] = PausedSnapshot(resumeDataByFile: [:], revision: downloadRevisions[modelId])
        downloadStates[modelId] = .paused(progress: progress)
    }

    func cancel(_ modelId: String) {
        downloadRevisions[modelId] = nil
        nearbyPicks[modelId] = nil
        releaseOrchestrationResources(for: modelId)
        pausedDownloads[modelId] = nil
        clearDownloadTracking(for: modelId)
        downloadStates[modelId] = .notStarted
        let wasResume = resumingModels.remove(modelId) != nil
        if repairingModels.remove(modelId) != nil {
            repairMessages[modelId] =
                wasResume
                ? L("Download cancelled. Completed files were kept.")
                : L("Repair cancelled. Completed files were kept.")
        }
    }

    func delete(_ model: MLXModel) async {
        releaseOrchestrationResources(for: model.id)
        pausedDownloads[model.id] = nil
        clearDownloadTracking(for: model.id)

        let modelID = model.id
        let modelName = model.name
        let isExternal = model.isExternallyOwned
        let localPath = model.localDirectory.path
        let cacheDirName = "models--\(model.id.replacingOccurrences(of: "/", with: "--"))"
        let cacheRoots = Self.hfCacheRoots()

        // The runtime quarantine starts before unload and remains closed
        // through filesystem mutation plus catalog invalidation. A request
        // that arrives after deletion begins therefore waits, then resolves
        // against the refreshed catalog instead of cold-loading weights in
        // the old unload-to-unlink window.
        let performDeletion: @Sendable () async throws -> Void = {
            defer {
                ModelManager.invalidateLocalModelsCache()
                NotificationCenter.default.post(name: .localModelsChanged, object: nil)
            }

            // Use-after-free guard: shut down the BatchEngine and drain the
            // stream-lifetime ModelLease before touching any owned files.
            if !modelName.isEmpty {
                let unloaded = await ModelRuntime.shared.unload(name: modelName)
                guard unloaded,
                    await ModelRuntime.shared.residencyIdentity(named: modelName) == nil
                else {
                    throw ModelDeletionError.unsafeUnload
                }
            }

            // Externally-discovered bundles (HF cache, LM Studio) are
            // read-only references. Forget the catalog record but never
            // unlink the source directory.
            if isExternal {
                ExternalModelLocator.forget(id: modelID)
                return
            }

            // Multi-GB recursive unlinks stay off MainActor while the actor
            // lease continues to quarantine this canonical model identity.
            let removalError: String? = await Task.detached(priority: .userInitiated) {
                () -> String? in
                let fm = FileManager.default
                if fm.fileExists(atPath: localPath) {
                    do {
                        try fm.removeItem(atPath: localPath)
                    } catch {
                        return error.localizedDescription
                    }
                }
                for cacheRoot in cacheRoots {
                    let cacheModelDir = cacheRoot.appendingPathComponent(cacheDirName)
                    if fm.fileExists(atPath: cacheModelDir.path) {
                        try? fm.removeItem(at: cacheModelDir)
                    }
                }
                return nil
            }.value
            if let removalError {
                throw ModelDeletionError.filesystem(removalError)
            }
        }

        do {
            // Synthetic migration entries can have no runtime name. They do
            // not participate in model loading, so retain the historical
            // direct-delete path while still refreshing the catalog.
            if modelName.isEmpty {
                try await performDeletion()
            } else {
                try await ModelRuntime.shared.withModelDeletionLease(
                    modelID: modelID,
                    modelName: modelName,
                    operation: performDeletion
                )
            }
        } catch {
            downloadStates[model.id] = .failed(
                error: error.localizedDescription
            )
            return
        }

        downloadStates[model.id] = .notStarted
    }

    func estimateSize(for model: MLXModel) async -> Int64? {
        // Read-through the on-disk size cache first (honoring its TTL for
        // revision-less entries) so re-opening the detail modal doesn't
        // re-hit the network. On a miss, fetch the tree-sum and write it
        // back so the value persists across launches.
        if let cached = ModelSizeCache.bytes(forId: model.id),
            ModelSizeCache.bytes(forId: ModelSSDResidency.weightFilesCacheKey(model.id)) != nil {
            return cached
        }
        let fetched = await HuggingFaceService.shared.estimateTotalSize(
            repoId: model.id,
            patterns: Self.downloadFilePatterns,
            excludedFiles: Self.downloadExcludedFiles
        )
        if let fetched {
            ModelSizeCache.record(id: model.id, bytes: fetched, revision: nil)
        }
        return fetched
    }

    // MARK: - Query Methods

    func effectiveState(for model: MLXModel) -> DownloadState {
        switch downloadStates[model.id] {
        case .downloading, .paused:
            return downloadStates[model.id] ?? .notStarted
        default:
            return model.isDownloaded ? .completed : (downloadStates[model.id] ?? .notStarted)
        }
    }

    func progress(for modelId: String) -> Double {
        switch downloadStates[modelId] {
        case .downloading(let progress), .paused(let progress): return progress
        case .completed: return 1.0
        default: return 0.0
        }
    }

    var activeDownloadsCount: Int {
        downloadStates.values.filter {
            if case .downloading = $0 { return true }
            return false
        }.count
    }

    func isActiveDownload(_ modelId: String) -> Bool {
        activeDownloadTasks[modelId] != nil
    }

    var totalDownloadedSizeBytes: Int64 { downloadedInventorySize.allocatedBytes }
    var totalDownloadedSize: Int64 { totalDownloadedSizeBytes }
    var totalDownloadedModelCount: Int { downloadedInventorySize.modelCount }

    var totalDownloadedSizeString: String {
        ByteCountFormatter.string(fromByteCount: totalDownloadedSizeBytes, countStyle: .file)
    }

    /// Recompute the on-disk size of the installed inventory off the main
    /// thread, then publish it. `inventoryCandidates` is
    /// `ModelManager.deduplicatedModels()` captured on the main actor; the
    /// installed subset is resolved here with `ModelManager.installedModels(among:)`,
    /// the same function behind the header count, so "N downloaded • size"
    /// describes one set. The walk (an `isDownloaded` probe plus a recursive
    /// size sum per model) is far too expensive to run synchronously in a
    /// SwiftUI body, which is where the header reads `totalDownloadedSizeString`.
    func refreshTotalDownloadedSize(inventoryCandidates: [MLXModel]) {
        Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                Self.measureDownloadedInventory(inventoryCandidates)
            }.value
            self?.downloadedInventorySize = snapshot
        }
    }

    nonisolated static func measureDownloadedInventory(_ candidates: [MLXModel]) -> DownloadedInventorySize {
        let installed = ModelManager.installedModels(among: candidates)
        let bytes = installed.reduce(Int64(0)) { partial, model in
            partial + (directoryAllocatedSize(at: model.localDirectory) ?? 0)
        }
        return DownloadedInventorySize(modelCount: installed.count, allocatedBytes: bytes)
    }

    // MARK: - State Management

    /// Sync download states for models, skipping any with active downloads.
    ///
    /// `isDownloaded` walks each model's directory on disk (`fileExists` plus a
    /// `contentsOfDirectory` enumeration). For a large list — notably the ~100
    /// OsaurusAI repos folded in by `applyOsaurusOrgFetch` — running that on the
    /// main actor blocks the UI, so the probe is done off-main and the resulting
    /// states are published back. This also warms `MLXModelDownloadCache`.
    func syncStates(for models: [MLXModel]) {
        let pending = models.filter { activeDownloadTasks[$0.id] == nil }
        guard !pending.isEmpty else { return }
        Task { @MainActor [weak self] in
            let states: [String: DownloadState] = await Task.detached(priority: .utility) {
                var result: [String: DownloadState] = [:]
                for model in pending {
                    result[model.id] = model.isDownloaded ? .completed : .notStarted
                }
                return result
            }.value
            guard let self else { return }
            // Re-check active downloads on apply: one may have started while the
            // off-main probe was in flight, and that live state must win.
            for (id, state) in states where self.activeDownloadTasks[id] == nil {
                self.downloadStates[id] = state
            }
        }
    }

    // MARK: - Private Helpers

    private func clearDownloadTracking(for modelId: String) {
        downloadTokens[modelId] = nil
        downloadMetrics[modelId] = nil
        progressSamples[modelId] = nil
        lastKnownSpeed[modelId] = nil
        lastPublishedProgress[modelId] = nil
        fileTransferProgress[modelId] = nil
        fileTransferBase[modelId] = nil
        fileTransferTotal[modelId] = nil
        pauseRequestedModels.remove(modelId)
        clearActivity(modelId)
    }

    /// Cancels the orchestration `Task` and tears down the per-model
    /// `DirectDownloader`. Safe to call from any path before transitioning
    /// to a terminal state. Doesn't touch `downloadStates` /
    /// `downloadMetrics` / `pausedDownloads` so callers stay in control of
    /// the published surface.
    private func releaseOrchestrationResources(for modelId: String) {
        activeDownloadTasks[modelId]?.cancel()
        activeDownloadTasks[modelId] = nil
        invalidateDownloaders(for: modelId)
    }

    /// Token-guarded terminal cleanup. Used by the orchestration `Task`'s
    /// completion / cancellation / failure paths so a concurrent
    /// `cancel(_:)` on the main path can't be silently overwritten by a
    /// stale completion. Returns `true` when the write actually landed —
    /// callers can use that to gate post-success side effects (notifications,
    /// cache invalidation, etc.).
    @discardableResult
    private func finalizeOrchestration(
        modelId: String,
        token: UUID,
        finalState: DownloadState,
        failureStage: String = "download",
        failureFilePath: String? = nil
    ) -> Bool {
        guard downloadTokens[modelId] == token else { return false }
        activeDownloadTasks[modelId] = nil
        downloadStates[modelId] = finalState
        clearDownloadTracking(for: modelId)
        pausedDownloads[modelId] = nil
        invalidateDownloaders(for: modelId)
        nearbyPlans[modelId] = nil
        nearbyOnlyModels.remove(modelId)
        if finalState == .completed { nearbyPicks[modelId] = nil }
        if case .failed(let error) = finalState {
            if resumingModels.contains(modelId) {
                repairMessages[modelId] = L("Download failed: \(error)")
            } else if repairingModels.contains(modelId) {
                repairMessages[modelId] = L("Repair failed: \(error)")
            }
            downloadAlert = Self.makeAlert(
                modelId: modelId,
                rawError: error,
                stage: failureStage,
                filePath: failureFilePath
            )
        }
        if case .paused = finalState {
            // Resume retains the repair intent and re-verifies existing files.
        } else {
            repairingModels.remove(modelId)
            resumingModels.remove(modelId)
        }
        return true
    }

    // MARK: - Transfer retry policy

    /// Attempts per file: one initial try plus up to three retries. Transient
    /// failures (Hugging Face rate limiting, connection blips) otherwise kill
    /// a multi-GB download that's 90% done and force a manual Retry.
    nonisolated static let maxTransferAttempts = 4

    nonisolated static func isRetryableTransferError(_ error: Error) -> Bool {
        if error is DirectDownloader.PauseInfo || error is CancellationError { return false }
        if let status = error as? DirectDownloader.HTTPStatusError {
            return status.statusCode == 408 || status.statusCode == 429
                || (500 ... 599).contains(status.statusCode)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet,
                .cannotDecodeContentData:
                // .cannotDecodeContentData is the downloader's size-mismatch
                // error: a truncated transfer, which a fresh attempt fixes.
                return true
            default:
                return false
            }
        }
        return false
    }

    /// Delay before retry number `attempt` (1-based): the server's
    /// `Retry-After` when it sent one (capped at 120s), otherwise
    /// exponential backoff capped at 15s.
    nonisolated static func transferRetryDelay(attempt: Int, error: Error) -> TimeInterval {
        if let status = error as? DirectDownloader.HTTPStatusError,
            let after = status.retryAfterSeconds, after > 0
        {
            return min(after, 120)
        }
        return min(pow(2.0, Double(attempt - 1)), 15)
    }

    /// Run `operation` detached and return its result, or `fallback` if it
    /// hasn't finished within `timeoutSeconds`. Unlike a task group, this
    /// never waits on the operation after the deadline: a child stuck in an
    /// uncancellable syscall (e.g. a keychain read blocked behind a pending
    /// ACL permission dialog) is simply orphaned, and the caller moves on.
    nonisolated static func firstResult<T: Sendable>(
        timeoutSeconds: UInt64,
        fallback: T,
        operation: @escaping @Sendable () async -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            @Sendable func resumeOnce(_ value: T) {
                let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                    if alreadyResumed { return false }
                    alreadyResumed = true
                    return true
                }
                if shouldResume { continuation.resume(returning: value) }
            }
            Task.detached(priority: .userInitiated) {
                resumeOnce(await operation())
            }
            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                resumeOnce(fallback)
            }
        }
    }

    nonisolated static func resolveURL(repoId: String, path: String, revision: String = "main") -> URL? {
        guard let safePath = HuggingFaceService.normalizedRemoteFilePath(path) else { return nil }
        guard !revision.isEmpty, !revision.contains("/"), revision != ".", revision != ".." else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "huggingface.co"
        comps.path = "/\(repoId)/resolve/\(revision)/\(safePath)"
        return comps.url
    }

    // MARK: - Disk-space preflight

    /// Safety margin on top of the raw byte count, to cover Hugging Face LFS
    /// pointers that can under-report file size and the OS's need for a small
    /// amount of headroom during the atomic rename at the tail of each file.
    nonisolated static let storageSafetyMarginBytes: Int64 = 256 * 1024 * 1024  // 256 MB

    /// Returns a user-visible refusal message if the download should be
    /// blocked, or `nil` if `freeBytes` is sufficient for `neededBytes`
    /// plus the safety margin.
    ///
    /// Extracted so the comparison can be unit-tested without mocking the
    /// filesystem.
    nonisolated static func storageRefusalMessage(
        neededBytes: Int64,
        freeBytes: Int64
    ) -> String? {
        // No new bytes to write (e.g. every file is already on disk from a
        // prior successful download) — never block on volume capacity.
        guard neededBytes > 0 else { return nil }
        guard neededBytes + storageSafetyMarginBytes > freeBytes else { return nil }
        let needed = ByteCountFormatter.string(fromByteCount: neededBytes, countStyle: .file)
        let free = ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)
        return
            "Not enough disk space to finish this download: need \(needed) free, only \(free) available."
    }

    /// Returns the free-for-important-usage byte count on the volume that
    /// hosts `url`. Delegates to `OsaurusPaths.volumeFreeBytes(forPath:)`
    /// so this service and `SystemMonitorService` share one query path —
    /// preventing the kind of drift that produced bug #964 (the system
    /// monitor reported 0 GB free while the downloader correctly saw
    /// tens of GB free, because the two used different APIs).
    /// Returns `nil` if both queries fail — callers should treat `nil` as
    /// "unknown, proceed" rather than "zero, block".
    nonisolated static func freeBytesOnVolume(containing url: URL) -> Int64? {
        OsaurusPaths.volumeFreeBytes(forPath: url.path)
    }

    /// Nearest ancestor of `url` that exists on disk, so volume-capacity
    /// queries have a statable path before the per-model dir is created.
    static func existingAncestor(of url: URL) -> URL? {
        var current = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return nil }
            current = parent
        }
        return current
    }

    private func updateDownloadProgress(
        modelId: String,
        token: UUID,
        completedBytes: Int64,
        totalBytes: Int64
    ) {
        guard downloadTokens[modelId] == token else { return }

        let fraction =
            totalBytes > 0
            ? min(1.0, Double(completedBytes) / Double(totalBytes)) : 0

        let now = Date().timeIntervalSince1970
        var samples = progressSamples[modelId] ?? []
        samples.append((timestamp: now, completed: completedBytes))
        let window: TimeInterval = 5.0
        samples = samples.filter { now - $0.timestamp <= window }
        progressSamples[modelId] = samples

        var speed: Double? = nil
        if let first = samples.first, let last = samples.last,
            last.timestamp > first.timestamp
        {
            let bytesDelta = Double(last.completed - first.completed)
            let timeDelta = last.timestamp - first.timestamp
            if timeDelta > 0 { speed = max(0, bytesDelta / timeDelta) }
        }
        if let speed, speed > 0 {
            lastKnownSpeed[modelId] = speed
        } else {
            speed = lastKnownSpeed[modelId]
        }

        var eta: Double? = nil
        if let speed, speed > 0, totalBytes > 0 {
            let remaining = Double(totalBytes - completedBytes)
            if remaining > 0 { eta = remaining / speed }
        }

        // Speed samples above are always recorded; only the UI-facing
        // `@Published` writes are coalesced.
        let last = lastPublishedProgress[modelId]
        guard
            Self.shouldPublishProgress(
                now: now,
                fraction: fraction,
                lastTime: last?.time,
                lastFraction: last?.fraction
            )
        else { return }
        lastPublishedProgress[modelId] = (time: now, fraction: fraction)

        let newState = DownloadState.downloading(progress: fraction)
        if downloadStates[modelId] != newState {
            downloadStates[modelId] = newState
        }
        downloadMetrics[modelId] = DownloadMetrics(
            bytesReceived: completedBytes,
            totalBytes: totalBytes,
            bytesPerSecond: speed,
            etaSeconds: eta
        )
    }

    /// Whether a progress update should be published to the UI. Publishes the
    /// first update, completion, any update after `progressPublishInterval`,
    /// or a jump of at least `progressPublishMinDelta`.
    nonisolated static func shouldPublishProgress(
        now: TimeInterval,
        fraction: Double,
        lastTime: TimeInterval?,
        lastFraction: Double?
    ) -> Bool {
        guard let lastTime, let lastFraction else { return true }
        if fraction >= 1.0 && lastFraction < 1.0 { return true }
        if now - lastTime >= progressPublishInterval { return true }
        return abs(fraction - lastFraction) >= progressPublishMinDelta
    }

    // MARK: - Background Top-Up

    private static let sentinelFilename = ".topup_done"

    /// Why a completeness check is running. The two modes differ in what they
    /// are allowed to pull, and the difference is the user's intent.
    ///
    /// A local bundle that disagrees with the Hub is not necessarily broken —
    /// it is frequently deliberate. Users strip tensors they do not need and
    /// hand-edit `config.json`. Before this split, every model load ran the
    /// same restore-to-the-repo logic as the Repair button, so a stripped
    /// bundle silently re-grew its weights on the next load and an edited
    /// config was overwritten with the Hub's.
    enum CompletenessIntent {
        /// The user pressed Repair. Restore the bundle to match the repo:
        /// weights included, and files whose size differs from the remote.
        case explicitRepair
        /// A load or a launch-time sweep. May only fill in small metadata
        /// that is ABSENT — never a weight shard, and never a file that
        /// already exists locally at any size.
        case automatic
    }

    /// Extensions treated as model weights. Automatic top-up never fetches
    /// these; only an explicit Repair does.
    nonisolated static let weightFileExtensions: Set<String> = [
        "safetensors", "bin", "gguf", "npz", "pt", "pth", "mlx",
    ]

    /// Seconds an automatic top-up waits for the remote file list. A model load waits for the top-up and goes on with the
    /// local files if there is no answer, so a connection that hangs must not hold it up.
    nonisolated static let automaticListingTimeout: TimeInterval = 5

    /// Checks for missing files and downloads them if the sentinel is absent.
    /// Writes the sentinel only when the remote check succeeds. Passing
    /// `clearSentinel: true` forces a fresh remote check (used by Repair).
    @discardableResult
    static func ensureComplete(
        for model: MLXModel,
        directory: URL,
        clearSentinel: Bool = false,
        intent: CompletenessIntent = .automatic,
        service: HuggingFaceService = .shared
    ) async -> Bool {
        let sentinel = directory.appendingPathComponent(sentinelFilename)
        if clearSentinel {
            try? FileManager.default.removeItem(at: sentinel)
        }
        guard !FileManager.default.fileExists(atPath: sentinel.path) else { return true }
        let success = await downloadMissingFiles(for: model, to: directory, intent: intent, service: service)
        if success {
            FileManager.default.createFile(atPath: sentinel.path, contents: nil)
        }
        return success
    }

    /// Which of `remote` this pass is allowed to write into `directory`.
    ///
    /// Pure so the intent rule is pinned by a test rather than only by a live
    /// run: the whole point is what does NOT get fetched, and an omission is
    /// invisible in a screenshot.
    nonisolated static func filesToFetch(
        remote: [HuggingFaceService.MatchedFile],
        under directory: URL,
        intent: CompletenessIntent
    ) -> [HuggingFaceService.MatchedFile] {
        let fm = FileManager.default
        return remote.filter { file in
            guard
                let local = HuggingFaceService.destinationURL(
                    forRemotePath: file.path,
                    under: directory
                )
            else { return true }

            let exists = fm.fileExists(atPath: local.path)

            if intent == .automatic {
                // Never attach the latest publisher revision to unverified old
                // weights. Only a complete explicit download/repair may stamp it.
                if file.path == ModelManifest.filename { return false }
                // Two things an automatic pass must never do, because both
                // undo deliberate work:
                //
                //   - refetch a weight shard the user deleted on purpose. A
                //     stripped bundle re-grew itself on the next load, which
                //     is what the user actually saw and reported.
                //   - overwrite a file that is present but differs from the
                //     Hub. "Differs" is the signature of a hand-edited
                //     config.json, not of damage.
                //
                // Both stay available behind the Repair button, which is the
                // surface that says out loud what it is about to do.
                let ext = (file.path as NSString).pathExtension.lowercased()
                if weightFileExtensions.contains(ext) { return false }
                return !exists
            }

            return (try? ModelFileIntegrity.matches(local, size: file.size, digest: file.digest)) != true
        }
    }

    /// Downloads any missing config/tokenizer files for a model into `directory`.
    /// Returns `true` if the remote file list was successfully fetched
    /// (regardless of whether anything was missing), `false` on network failure.
    @discardableResult
    static func downloadMissingFiles(
        for model: MLXModel,
        to directory: URL,
        intent: CompletenessIntent = .automatic,
        service: HuggingFaceService = .shared
    ) async -> Bool {
        let remoteFiles = await service.fetchMatchingFiles(
            repoId: model.id,
            patterns: downloadFilePatterns,
            excludedFiles: downloadExcludedFiles,
            timeout: intent == .automatic ? automaticListingTimeout : nil
        )
        guard let remoteFiles else { return false }

        let missing = filesToFetch(remote: remoteFiles, under: directory, intent: intent)
        let suppressed = remoteFiles.count - missing.count
        if intent == .automatic, suppressed > 0 {
            downloadLog.debug(
                "top-up: \(suppressed) remote file(s) not fetched for \(model.id, privacy: .public) — already present, or weights that only Repair may restore"
            )
        }
        guard !missing.isEmpty else { return true }

        let downloader = DirectDownloader()
        defer { downloader.invalidate() }
        var allSucceeded = true
        for file in missing {
            // Honor cancellation between shard fetches so a cancelled load /
            // app shutdown doesn't keep pulling a long tail of missing files.
            if Task.isCancelled { return false }
            guard
                let url = resolveURL(repoId: model.id, path: file.path),
                let dest = HuggingFaceService.destinationURL(
                    forRemotePath: file.path,
                    under: directory
                )
            else {
                allSucceeded = false
                continue
            }
            do {
                try await downloader.download(
                    from: url,
                    to: dest,
                    expectedSize: file.size,
                    onProgress: { _, _ in }
                )
            } catch {
                allSucceeded = false
            }
        }
        return allSucceeded
    }

    /// Silently downloads missing config/tokenizer files for models that are
    /// already considered "downloaded". Runs sequentially to avoid hammering
    /// the HF API. Does not mutate `downloadStates` so the UI stays stable.
    /// Only runs once per app lifecycle.
    func topUpCompletedModels(_ models: [MLXModel]) async {
        guard !hasRunTopUp else { return }
        hasRunTopUp = true
        // `isDownloaded` walks each model's directory on a cache miss — a
        // synchronous scan that, run inline on this @MainActor type, tripped
        // the main-thread hang watchdog at launch with many models. Resolve
        // the disk check off the main actor, then apply the main-actor
        // `isActiveDownload` filter back here.
        let downloaded = await Task.detached(priority: .utility) {
            models.filter { $0.isDownloaded }
        }.value
        let candidates = downloaded.filter { !isActiveDownload($0.id) }
        guard !candidates.isEmpty else { return }

        for model in candidates {
            // Stop the (best-effort, lifecycle-once) top-up sweep promptly if
            // the surrounding task is cancelled (e.g. app teardown) instead of
            // walking the full candidate list.
            if Task.isCancelled { return }
            await Self.downloadMissingFiles(
                for: model,
                to: model.localDirectory,
                intent: .automatic
            )
        }
    }

    nonisolated static func directoryAllocatedSize(at url: URL) -> Int64? {
        let fileManager = FileManager.default
        var total: Int64 = 0
        guard
            let enumerator = fileManager.enumerator(
                at: url.resolvingSymlinksInPath(),
                includingPropertiesForKeys: [
                    .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey,
                ],
                options: [],
                errorHandler: nil
            )
        else { return nil }
        for case let fileURL as URL in enumerator {
            do {
                let rv = try fileURL.resolvingSymlinksInPath().resourceValues(forKeys: [
                    .isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey,
                ])
                guard rv.isRegularFile == true else { continue }
                if let allocated = rv.totalFileAllocatedSize ?? rv.fileAllocatedSize {
                    total += Int64(allocated)
                } else if let size = rv.fileSize {
                    total += Int64(size)
                }
            } catch { continue }
        }
        return total
    }

    private static func hfCacheRoots() -> [URL] {
        let fm = FileManager.default
        var roots: [URL] = []
        if let envCache = ProcessInfo.processInfo.environment["HF_HUB_CACHE"], !envCache.isEmpty {
            roots.append(
                URL(
                    fileURLWithPath: (envCache as NSString).expandingTildeInPath,
                    isDirectory: true
                )
            )
        }
        if let envHome = ProcessInfo.processInfo.environment["HF_HOME"], !envHome.isEmpty {
            let expanded = (envHome as NSString).expandingTildeInPath
            roots.append(
                URL(fileURLWithPath: expanded, isDirectory: true).appendingPathComponent("hub")
            )
        }
        let home = fm.homeDirectoryForCurrentUser
        roots.append(home.appendingPathComponent(".cache/huggingface/hub"))
        if let appCaches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            roots.append(appCaches.appendingPathComponent("huggingface/hub"))
        }
        return roots
    }
}

// MARK: - Direct file downloader with session-level delegate

/// Downloads files using a session-level URLSessionDownloadDelegate for reliable
/// per-byte progress reporting. Supports per-file pause / resume via
/// `URLSessionDownloadTask.cancel(byProducingResumeData:)` so a paused
/// download can pick up from the same byte offset on resume.
final class DirectDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    /// Thrown by `download(...)` when the user paused the in-flight task via
    /// `pause()`. Carries the resume-data blob (when the server cooperates
    /// with HTTP Range; nil otherwise) plus the highest byte count seen so
    /// far so the orchestration can compute global progress for `.paused`.
    struct PauseInfo: Error {
        let resumeData: Data?
        let bytesDownloaded: Int64
    }

    /// Non-2xx terminal response, carrying enough for the retry policy to
    /// distinguish transient throttling (429/5xx, optional `Retry-After`)
    /// from permanent failures (404/401/403).
    struct HTTPStatusError: LocalizedError {
        let statusCode: Int
        let retryAfterSeconds: Double?
        var errorDescription: String? { "HTTP \(statusCode)" }
    }

    private let lock = NSLock()
    private var currentContinuation: CheckedContinuation<Void, Error>?
    private var currentDownloadTask: URLSessionDownloadTask?
    private var currentDestination: URL?
    private var currentExpectedSize: Int64?
    private var currentExpectedDigest: ModelFileDigest?
    private var onProgress: (@Sendable (Int64, Int64) -> Void)?
    private var onVerifying: (@Sendable () -> Void)?
    private var lastProgressTime: CFAbsoluteTime = 0
    private var lastBytesWritten: Int64 = 0
    /// Set by `pause()` so the `didCompleteWithError(NSURLErrorCancelled)`
    /// delegate callback knows to swallow the cancellation — the
    /// `cancelByProducingResumeData` callback owns the continuation
    /// resumption with `PauseInfo`.
    private var pauseRequested = false
    /// Set under `lock` before `invalidateAndCancel()`. Creating a task on an
    /// invalidated `URLSession` raises an uncatchable NSGenericException, and
    /// orchestration teardown (`invalidate()` in a `defer` / pause + cancel)
    /// races with the next `download(...)` call; the flag turns that race
    /// into a thrown `URLError(.cancelled)` instead of a crash.
    private var isInvalidated = false
    private static let progressInterval: CFAbsoluteTime = 0.25

    /// Non-nil while a large file is being fetched as parallel Range requests.
    private var chunked: ChunkedFileDownloader?

    private lazy var session: URLSession = {
        GlobalProxySettings.makeSession(base: .default, delegate: self, delegateQueue: nil)
    }()

    func download(
        from url: URL,
        to destination: URL,
        expectedSize: Int64,
        expectedDigest: ModelFileDigest? = nil,
        resumeData: Data? = nil,
        seed: URL? = nil,
        onVerifying: @escaping @Sendable () -> Void = {},
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // A pause from a *previous* transfer must not bleed into this one:
        // the chunked branch below reads `pauseRequested` after the probe, so
        // a stale flag on a reused downloader would pause every future call
        // on sight. Clearing it here means only a pause that arrives during
        // this call counts — the legacy path re-clears under its own lock.
        lock.withLock { pauseRequested = false }

        // Large weight shards go out as parallel Range requests; a single
        // connection to the Hugging Face CDN caps well below most links.
        // `resumeData` means the caller is continuing a legacy single-task
        // transfer, so honor that rather than restarting it as chunks.
        if resumeData == nil, expectedSize >= ChunkedFileDownloader.minimumChunkableSize,
            let metadata = try? await ChunkedFileDownloader.probe(url: url),
            metadata.isChunkable
        {
            guard metadata.size == expectedSize else {
                throw URLError(
                    .cannotDecodeContentData,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Size mismatch between the repository manifest and download"
                    ]
                )
            }
            if case .sha256(let expected) = expectedDigest, let actual = metadata.sha256,
                expected.lowercased() != actual.lowercased()
            {
                throw URLError(
                    .cannotDecodeContentData,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Checksum mismatch: the repository changed during download. Retry to refresh its file list."
                    ]
                )
            }
            let downloader = ChunkedFileDownloader()
            enum Gate { case proceed, paused, invalidated }
            let gate = lock.withLock { () -> Gate in
                if isInvalidated { return .invalidated }
                if pauseRequested { return .paused }
                chunked = downloader
                return .proceed
            }
            switch gate {
            case .invalidated:
                throw URLError(.cancelled)
            case .paused:
                throw PauseInfo(resumeData: nil, bytesDownloaded: 0)
            case .proceed:
                break
            }
            defer { lock.withLock { chunked = nil } }
            try await downloader.download(
                from: url,
                to: destination,
                metadata: HuggingFaceFileMetadata(
                    commitSHA: metadata.commitSHA,
                    size: metadata.size,
                    sha256: {
                        if case .sha256(let expected) = expectedDigest { return expected }
                        return metadata.sha256
                    }(),
                    acceptsRanges: metadata.acceptsRanges
                ),
                seed: seed,
                onVerifying: onVerifying,
                onProgress: onProgress
            )
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if self.isInvalidated {
                lock.unlock()
                continuation.resume(throwing: URLError(.cancelled))
                return
            }
            self.currentContinuation = continuation
            self.currentDestination = destination
            self.currentExpectedSize = expectedSize
            self.currentExpectedDigest = expectedDigest
            self.onProgress = onProgress
            self.onVerifying = onVerifying
            self.lastProgressTime = 0
            self.lastBytesWritten = 0
            self.pauseRequested = false
            let task: URLSessionDownloadTask
            if let resumeData {
                task = session.downloadTask(withResumeData: resumeData)
            } else {
                var request = URLRequest(url: url)
                // Presigned CDN URLs (the onboarding proxy route) carry their
                // auth in the query string; same token-hygiene rule as the
                // redirect handler below — the user's HF token only ever
                // travels to huggingface.co itself.
                if url.host == "huggingface.co" {
                    HuggingFaceAuth.authorize(&request)
                }
                task = session.downloadTask(with: request)
            }
            self.currentDownloadTask = task
            lock.unlock()
            task.resume()
        }
    }

    /// Suspends the in-flight download, capturing `URLSession`-level resume
    /// data so a future `download(...resumeData:)` call can continue from
    /// the same byte offset. If no download is in flight, this is a no-op.
    ///
    /// The chunked path needs no resume blob — its `.part.json` manifest
    /// already records which chunks are durable — so it reports `nil` resume
    /// data and picks up from the manifest on the next `download` call. The
    /// flag is set unconditionally so a pause landing during the metadata
    /// probe, before any task exists, still stops the transfer.
    func pause() {
        lock.lock()
        self.pauseRequested = true
        if let chunked = self.chunked {
            lock.unlock()
            chunked.pause()
            return
        }
        guard let task = self.currentDownloadTask else {
            lock.unlock()
            return
        }
        lock.unlock()
        task.cancel(byProducingResumeData: { [weak self] data in
            self?.handlePauseCompletion(resumeData: data)
        })
    }

    private func handlePauseCompletion(resumeData: Data?) {
        lock.lock()
        // Race-guard: `didCompleteWithError(NSURLErrorCancelled)` may have
        // also fired and already cleared the continuation. In that case
        // there's nothing to resume — the swallow-on-pause path in the
        // delegate kept things consistent.
        guard let continuation = self.currentContinuation, self.pauseRequested else {
            lock.unlock()
            return
        }
        let bytes = self.lastBytesWritten
        self.currentContinuation = nil
        self.currentDownloadTask = nil
        self.currentDestination = nil
        self.currentExpectedSize = nil
        self.onProgress = nil
        self.onVerifying = nil
        self.pauseRequested = false
        lock.unlock()
        continuation.resume(throwing: PauseInfo(resumeData: resumeData, bytesDownloaded: bytes))
    }

    func invalidate() {
        lock.lock()
        isInvalidated = true
        let chunked = self.chunked
        lock.unlock()
        chunked?.invalidate()
        session.invalidateAndCancel()
    }

    /// Terminal session teardown. Flush any continuation the per-task
    /// callbacks didn't get to (e.g. a task cancelled by
    /// `invalidateAndCancel()` racing the flag set above) so the awaiting
    /// downloader never deadlocks.
    func urlSession(_: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.lock()
        isInvalidated = true
        let continuation = currentContinuation
        currentContinuation = nil
        currentDownloadTask = nil
        currentDestination = nil
        currentExpectedSize = nil
        onProgress = nil
        onVerifying = nil
        pauseRequested = false
        lock.unlock()
        continuation?.resume(throwing: error ?? URLError(.cancelled))
    }

    /// `resolve/main` URLs 302-redirect to Hugging Face's CDN. Don't leak the
    /// user's access token to that (or any other) third-party host: the
    /// Authorization header only travels while the request stays on the host
    /// it was originally sent to. Mirrors what `huggingface_hub` does.
    func urlSession(
        _: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        if redirected.url?.host != task.originalRequest?.url?.host {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(redirected)
    }

    func urlSession(
        _: URLSession,
        downloadTask _: URLSessionDownloadTask,
        didResumeAtOffset fileOffset: Int64,
        expectedTotalBytes _: Int64
    ) {
        // URLSession reports cumulative `totalBytesWritten` across resumes,
        // so we just seed `lastBytesWritten` with the offset and the next
        // `didWriteData` callback will report the absolute total.
        lock.lock()
        self.lastBytesWritten = fileOffset
        lock.unlock()
    }

    func urlSession(
        _: URLSession,
        downloadTask _: URLSessionDownloadTask,
        didWriteData _: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        self.lastBytesWritten = totalBytesWritten
        let elapsed = now - lastProgressTime
        let isFileComplete =
            totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite
        guard elapsed >= Self.progressInterval || isFileComplete else {
            lock.unlock()
            return
        }
        lastProgressTime = now
        let progress = onProgress
        lock.unlock()
        progress?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock()
        let continuation = currentContinuation
        let destination = currentDestination
        let expectedSize = currentExpectedSize
        let expectedDigest = currentExpectedDigest
        let verifying = onVerifying
        currentContinuation = nil
        currentDownloadTask = nil
        currentDestination = nil
        currentExpectedSize = nil
        onProgress = nil
        onVerifying = nil
        pauseRequested = false
        lock.unlock()
        guard let continuation, let destination else { return }

        if let http = downloadTask.response as? HTTPURLResponse,
            !(200 ..< 300).contains(http.statusCode)
        {
            continuation.resume(
                throwing: HTTPStatusError(
                    statusCode: http.statusCode,
                    retryAfterSeconds: http.value(forHTTPHeaderField: "Retry-After")
                        .flatMap(Double.init)
                )
            )
            return
        }

        do {
            let fm = FileManager.default
            // URLSession's temporary directory may be on another volume.
            // Stage beside the destination, validate, then atomically replace.
            let staged = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).download")
            defer { try? fm.removeItem(at: staged) }
            try fm.moveItem(at: location, to: staged)
            if let expectedSize, expectedSize > 0 {
                verifying?()
                try ModelFileIntegrity.validate(staged, size: expectedSize, digest: expectedDigest) {
                    try self.lock.withLock {
                        guard !self.isInvalidated else { throw CancellationError() }
                        guard !self.pauseRequested else {
                            throw PauseInfo(resumeData: nil, bytesDownloaded: self.lastBytesWritten)
                        }
                    }
                }
            }
            try lock.withLock {
                guard !isInvalidated else { throw CancellationError() }
                guard !pauseRequested else { throw PauseInfo(resumeData: nil, bytesDownloaded: 0) }
                try ModelFileIntegrity.commit(staged: staged, to: destination)
            }
            continuation.resume()
        } catch {
            continuation.resume(throwing: error)
        }
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        lock.lock()
        // When pause is in flight the `cancelByProducingResumeData` callback
        // will resume the continuation with `PauseInfo`. Swallow the
        // cancellation here so we don't double-resume.
        if pauseRequested {
            lock.unlock()
            return
        }
        let continuation = currentContinuation
        currentContinuation = nil
        currentDownloadTask = nil
        currentDestination = nil
        currentExpectedSize = nil
        onProgress = nil
        onVerifying = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}
