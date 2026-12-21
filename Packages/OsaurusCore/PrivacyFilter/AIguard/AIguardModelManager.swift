//
//  AIguardModelManager.swift
//  osaurus / PrivacyFilter
//
//  Downloads, caches, and loads the AIguard-0.6B-PII-Chinese MLX model
//  (`OsaurusAI/aiguard-pii-chinese-mlx-8bit`, ~633 MB, 8-bit MLX conversion of
//  `ZJUICSR/AIguard-pii-detection-fast`, Apache 2.0) for high-precision Chinese
//  PII detection without over-redacting normal Chinese prose.
//
//  Download + disk I/O run off the main thread; `@Published` state is published
//  back on the main actor.
//

import Combine
import Foundation

public enum AIguardDownloadState: Equatable, Sendable {
    case idle
    case downloading(progress: Double)
    case ready
    case failed(String)
}

@MainActor
public final class AIguardModelManager: ObservableObject {
    public static let shared = AIguardModelManager()

    /// Source repo on HuggingFace. Public so it can be retargeted in tests.
    nonisolated(unsafe) public static var repoId: String = "OsaurusAI/aiguard-pii-chinese-mlx-8bit"
    nonisolated(unsafe) public static var revision: String = "main"
    nonisolated static let version = "aiguard-pii-chinese-mlx-8bit-v1"

    /// Files fetched for a complete on-disk bundle.
    nonisolated static let requiredFiles = [
        "model.safetensors",
        "config.json",
        "vocab.json",
        "merges.txt",
        "tokenizer.json",
        "tokenizer_config.json",
        "special_tokens_map.json",
        "added_tokens.json",
    ]

    @Published public private(set) var state: AIguardDownloadState = .idle

    private var detector = AIguardPrivacyDetector()
    private var downloadTask: Task<Void, Never>?
    private var backendObserver: NSObjectProtocol?

    private init() {
        if Self.bundleExists() { state = .ready }
        backendObserver = NotificationCenter.default.addObserver(
            forName: LocalRuntimeBackendStore.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleLocalRuntimeBackendSettingsChanged()
            }
        }
    }

    /// Unloads resident AIguard weights on whichever engine became inactive
    /// after `.privacyNER` backend settings changed.
    func handleLocalRuntimeBackendSettingsChanged() async {
        if activeTrexBackend() != nil {
            await unloadVMLXDetectorIfLoaded()
        } else {
            await unloadTrexDetector()
        }
    }

    private func unloadVMLXDetectorIfLoaded() async {
        guard await detector.isLoaded else { return }
        await MetalGate.shared.enterModelTeardown(model: "aiguard-vmlx-unload")
        detector = AIguardPrivacyDetector()
        await MetalGate.shared.exitModelTeardown(model: "aiguard-vmlx-unload")
    }

    private func unloadTrexDetector() async {
        await LocalRuntimeBackends.trexPrivacyNER?.unload(kind: .aiguard)
        #if canImport(TrexLM)
            await TrexPrivacyNERBackend.shared.unload(kind: .aiguard)
        #endif
    }

    // MARK: - Locations

    nonisolated public static func directoryURL() -> URL {
        OsaurusPaths.root()
            .appendingPathComponent("aux-models", isDirectory: true)
            .appendingPathComponent(version, isDirectory: true)
    }

    nonisolated public static func bundleExists(at directory: URL = directoryURL()) -> Bool {
        let fm = FileManager.default
        return requiredFiles.allSatisfy {
            fm.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    nonisolated private static func resolveURL(file: String) -> URL? {
        URL(string: "https://huggingface.co/\(repoId)/resolve/\(revision)/\(file)")
    }

    // MARK: - Download

    public func startDownload() {
        if case .downloading = state { return }
        downloadTask?.cancel()
        state = .downloading(progress: 0)
        downloadTask = Task { [weak self] in
            await self?.downloadFromHub()
            self?.downloadTask = nil
        }
    }

    /// Copies the bundle from a nearby Mac, then loads it as a download would.
    /// Falls back to Hugging Face on any transfer or checksum failure.
    func startDownload(fromNearby offer: NearbyOffer) {
        if case .downloading = state { return }
        downloadTask?.cancel()
        state = .downloading(progress: 0)
        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.copy(from: offer)
                try await self.finishInstall()
            } catch {
                if Task.isCancelled {
                    self.state = .idle
                    self.downloadTask = nil
                    return
                }
                print("[AIguard] Nearby copy failed, downloading from Hugging Face: \(error.localizedDescription)")
                self.state = .downloading(progress: 0)
                await self.downloadFromHub()
            }
            self.downloadTask = nil
        }
    }

    private func downloadFromHub() async {
        do {
            try await Self.downloadBundle(files: Self.requiredFiles, into: Self.directoryURL()) { [weak self] progress in
                Task { @MainActor in
                    if case .downloading = self?.state {
                        self?.state = .downloading(progress: progress)
                    }
                }
            }
            try await finishInstall()
        } catch is CancellationError {
            state = .idle
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func copy(from offer: NearbyOffer) async throws {
        guard let node = ModelShareService.shared.node else { throw NearbyTransferError.notRunning }
        let files = offer.model.files.filter { Self.requiredFiles.contains($0.path) }
        guard Set(files.map(\.path)) == Set(Self.requiredFiles) else { throw AIguardModelError.bundleMissing }
        if let hub = try? await HuggingFaceService.shared.fetchDownloadFiles(
            repoId: Self.repoId,
            patterns: Self.requiredFiles
        ) {
            for file in hub {
                guard case .sha256(let expected) = file.digest else { continue }
                let offered = files.first { $0.path == file.path }
                guard offered?.sha256.caseInsensitiveCompare(expected) == .orderedSame else {
                    throw NearbyTransferError.contentMismatch(path: file.path)
                }
            }
        }
        try await NearbyBundleTransfer.fetch(
            node: node,
            source: offer.source,
            files: files,
            into: Self.directoryURL()
        ) { [weak self] received, total in
            Task { @MainActor in
                guard total > 0, case .downloading = self?.state else { return }
                self?.state = .downloading(progress: Double(received) / Double(total))
            }
        }
    }

    private func finishInstall() async throws {
        try await loadIfNeeded()
        state = .ready
        PrivacyFilterStore.enableAIDetectionAfterInstall()
    }

    public func cancel() {
        downloadTask?.cancel()
        downloadTask = nil
        if case .downloading = state { state = .idle }
    }

    public func remove() {
        cancel()
        try? FileManager.default.removeItem(at: Self.directoryURL())
        state = .idle
        Task { @MainActor in
            await self.unloadVMLXDetectorIfLoaded()
            await self.unloadTrexDetector()
        }
    }

    nonisolated static func makeDownloadSession(delegate: URLSessionTaskDelegate) -> URLSession {
        GlobalProxySettings.makeSession(base: .default, delegate: delegate, delegateQueue: nil)
    }

    nonisolated private static func downloadBundle(
        files: [String],
        into directory: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fm = FileManager.default
        let staging = directory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let session = makeDownloadSession(delegate: AIguardHFRedirectAuthStripper.shared)
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            guard let url = resolveURL(file: file) else {
                throw AIguardModelError.badURL(file)
            }
            var request = URLRequest(url: url)
            HuggingFaceAuth.authorize(&request)
            let (tempURL, response) = try await session.download(
                for: request,
                delegate: AIguardHFRedirectAuthStripper.shared
            )
            if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                throw AIguardModelError.httpStatus(file, http.statusCode)
            }
            let dest = staging.appendingPathComponent(file)
            try fm.moveItem(at: tempURL, to: dest)
            progress(Double(index + 1) / Double(files.count))
        }

        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in files {
            let dest = directory.appendingPathComponent(file)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: staging.appendingPathComponent(file), to: dest)
        }
    }

    // MARK: - Load + detect

    private func activeTrexBackend() -> (any LocalPrivacyNERBackend)? {
        guard LocalRuntimeBackendStore.shared.resolvedEngine(
            for: .privacyNER,
            modelId: Self.repoId,
            modelName: PrivacyAIBackend.aiguard.rawValue
        ) == .trex,
            let trex = LocalRuntimeBackends.trexPrivacyNER
        else { return nil }
        return trex
    }

    public func loadIfNeeded() async throws {
        let dir = Self.directoryURL()
        guard Self.bundleExists(at: dir) else { throw AIguardModelError.bundleMissing }
        if let trex = activeTrexBackend() {
            await unloadVMLXDetectorIfLoaded()
            try await trex.loadIfNeeded(kind: .aiguard, directory: dir)
            return
        }
        await unloadTrexDetector()
        try await detector.loadIfNeeded(bundle: dir)
    }

    public func modelSpans(in text: String) async -> [(category: EntityCategory, range: Range<String.Index>)] {
        if let trex = activeTrexBackend() {
            guard Self.bundleExists() else { return [] }
            let spans = (try? await trex.detectEntities(
                kind: .aiguard,
                directory: Self.directoryURL(),
                text: text
            )) ?? []
            return spans.compactMap { span in
                guard let category = span.category,
                    span.characterRange.lowerBound >= 0,
                    span.characterRange.lowerBound < span.characterRange.upperBound,
                    let lo = text.index(
                        text.startIndex,
                        offsetBy: span.characterRange.lowerBound,
                        limitedBy: text.endIndex
                    ),
                    let hi = text.index(
                        text.startIndex,
                        offsetBy: span.characterRange.upperBound,
                        limitedBy: text.endIndex
                    ),
                    lo < hi
                else { return nil }
                return (category, lo ..< hi)
            }
        }
        if !(await detector.isLoaded) {
            guard Self.bundleExists() else { return [] }
            try? await loadIfNeeded()
        }
        return await detector.modelSpans(in: text)
    }
}

private final class AIguardHFRedirectAuthStripper: NSObject, URLSessionTaskDelegate {
    static let shared = AIguardHFRedirectAuthStripper()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        var redirected = request
        if redirected.url?.host != task.originalRequest?.url?.host {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return redirected
    }
}

public enum AIguardModelError: LocalizedError {
    case badURL(String)
    case httpStatus(String, Int)
    case bundleMissing

    public var errorDescription: String? {
        switch self {
        case .badURL(let f): return "Invalid download URL for \(f)"
        case .httpStatus(let f, let code): return "Download of \(f) failed (HTTP \(code))"
        case .bundleMissing: return "AIguard Chinese PII model bundle is not present on disk"
        }
    }
}
