//
//  MetalSafeEmbedder.swift
//  osaurus
//
//  VecturaEmbedder wrapper that coordinates embedding work with MLX
//  generation through MetalGate. Pass this to VecturaKit instances so all
//  search and indexing operations are automatically Metal-safe.
//

import Foundation
import MLXEmbedders
import MLXLMCommon
import VecturaKit

private final class EmbedderBackendObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: NSObjectProtocol?

    func install(_ token: NSObjectProtocol) {
        lock.withLock { self.token = token }
    }

    deinit {
        if let token = lock.withLock({ token }) {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

public actor MetalSafeEmbedder: VecturaEmbedder {
    private let inner: any VecturaEmbedder
    private let maxTextsPerGateHold: Int?
    private let profile: EmbeddingProfile?
    private let backendObserver = EmbedderBackendObserverBox()

    /// - Parameter maxTextsPerGateHold: texts embedded per exclusive gate
    ///   hold. A transformer pass over a whole index rebuild would otherwise
    ///   block generation for its full duration; `nil` keeps one hold per call.
    /// - Parameter profile: resolved launch profile enabling dynamic routing to
    ///   `LocalRuntimeBackends.trexEmbedding` when the TREX engine is selected.
    public init(
        inner: any VecturaEmbedder,
        maxTextsPerGateHold: Int? = nil,
        profile: EmbeddingProfile? = nil
    ) {
        self.inner = inner
        self.maxTextsPerGateHold = maxTextsPerGateHold.map { max(1, $0) }
        self.profile = profile
        if profile != nil {
            let box = backendObserver
            let token = NotificationCenter.default.addObserver(
                forName: LocalRuntimeBackendStore.didChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { await self?.handleLocalRuntimeBackendSettingsChanged() }
            }
            box.install(token)
        }
    }

    /// Unloads resident embedding weights on whichever engine became inactive
    /// when `.embedding` switches between vMLX and TREX.
    func handleLocalRuntimeBackendSettingsChanged() async {
        guard let profile else { return }
        let resolved = LocalRuntimeBackendStore.shared.resolvedEngine(
            for: .embedding,
            modelId: profile.modelId,
            modelName: profile.apiName
        )
        if resolved == .trex {
            await unloadInactiveVMLXInner()
        } else {
            await LocalRuntimeBackends.trexEmbedding?.unload(modelId: profile.modelId)
            #if canImport(TrexLM)
                await TrexEmbeddingBackend.shared.unload(modelId: profile.modelId)
            #endif
        }
    }

    private func unloadInactiveVMLXInner() async {
        if let transformer = inner as? VMLXTransformerEmbedder {
            await transformer.unloadIfIdle()
        } else if let model2vec = inner as? VMLXModel2VecEmbedder {
            await model2vec.unload()
        }
    }

    public var dimension: Int {
        get async throws { try await inner.dimension }
    }

    private func activeTrexEmbeddingRoute()
        -> (backend: any LocalEmbeddingBackend, profile: EmbeddingProfile, directory: URL)?
    {
        guard let profile,
            LocalRuntimeBackendStore.shared.resolvedEngine(
                for: .embedding,
                modelId: profile.modelId,
                modelName: profile.apiName
            ) == .trex,
            let backend = LocalRuntimeBackends.trexEmbedding
        else { return nil }

        let resolvedDir: URL?
        if let dir = profile.directory {
            resolvedDir = dir
        } else if profile.backend == .model2vec {
            resolvedDir = VMLXModel2VecEmbedder.locateModelDirectory(modelName: profile.apiName)
        } else {
            resolvedDir = nil
        }
        guard let directory = resolvedDir else { return nil }
        return (backend, profile, directory)
    }

    public func embed(texts: [String]) async throws -> [[Float]] {
        let started = Date()
        if let route = activeTrexEmbeddingRoute() {
            await unloadInactiveVMLXInner()
            do {
                let request = LocalEmbeddingRequest(
                    modelId: route.profile.modelId,
                    directory: route.directory,
                    texts: texts,
                    role: EmbeddingRole.current,
                    pooling: route.profile.pooling,
                    dimensions: route.profile.dimension,
                    maxSequenceLength: route.profile.maxSequenceLength,
                    normalize: true
                )
                let batch = try await route.backend.embed(request)
                logActivity(
                    texts: texts,
                    dimensions: batch.embeddings.first?.count ?? batch.dimension,
                    started: started,
                    error: nil
                )
                return batch.embeddings
            } catch {
                logActivity(texts: texts, dimensions: nil, started: started, error: error)
                throw error
            }
        }
        let chunkSize = maxTextsPerGateHold ?? max(texts.count, 1)
        var result: [[Float]] = []
        result.reserveCapacity(texts.count)
        do {
            var start = texts.startIndex
            repeat {
                let end = min(start + chunkSize, texts.endIndex)
                // Throws CancellationError if cancelled while waiting; no gate
                // is held on that path, so the exit pairing is untouched.
                try await MetalGate.shared.enterEmbedding()
                do {
                    result += try await inner.embed(texts: Array(texts[start..<end]))
                    await MetalGate.shared.exitEmbedding()
                } catch {
                    await MetalGate.shared.exitEmbedding()
                    throw error
                }
                start = end
            } while start < texts.endIndex
            logActivity(texts: texts, dimensions: result.first?.count, started: started, error: nil)
            return result
        } catch {
            logActivity(texts: texts, dimensions: nil, started: started, error: error)
            throw error
        }
    }

    public func embed(text: String) async throws -> [Float] {
        if activeTrexEmbeddingRoute() != nil {
            return try await embed(texts: [text]).first ?? []
        }
        try await MetalGate.shared.enterEmbedding()
        let started = Date()
        do {
            let result = try await inner.embed(text: text)
            await MetalGate.shared.exitEmbedding()
            logActivity(texts: [text], dimensions: result.count, started: started, error: nil)
            return result
        } catch {
            await MetalGate.shared.exitEmbedding()
            logActivity(texts: [text], dimensions: nil, started: started, error: error)
            throw error
        }
    }

    /// One Insights `embedding` row per batch (metadata only — never the
    /// texts). Every local embedding — memory recall, tool/skill index,
    /// `/v1/embeddings` — funnels through this actor, so this is the single
    /// place that sees all of them. HTTP requests are skipped: that handler
    /// logs its own row.
    private func logActivity(texts: [String], dimensions: Int?, started: Date, error: Error?) {
        MediaActivityLogger.logEmbedding(
            model: EmbeddingService.modelName,
            textCount: texts.count,
            totalChars: texts.reduce(0) { $0 + $1.count },
            dimensions: dimensions,
            purpose: MediaActivityLogger.embeddingPurpose,
            durationMs: Date().timeIntervalSince(started) * 1000,
            error: error?.localizedDescription
        )
    }
}

public actor VMLXModel2VecEmbedder: VecturaEmbedder {
    private let modelName: String
    private let dimensionValue: Int
    private let tokenizerLoader: any TokenizerLoader
    private let directory: URL?
    private var pipeline: Model2VecStaticEmbeddingPipeline?

    /// - Parameter directory: a downloaded Model2Vec bundle. `nil` resolves
    ///   the built-in model through `locateModelDirectory(modelName:)`.
    public init(
        modelName: String,
        dimension: Int,
        tokenizerLoader: any TokenizerLoader,
        directory: URL? = nil
    ) {
        self.modelName = modelName
        self.dimensionValue = dimension
        self.tokenizerLoader = tokenizerLoader
        self.directory = directory
    }

    public var dimension: Int {
        get async throws { dimensionValue }
    }

    public var isLoaded: Bool { pipeline != nil }

    public func unload() async {
        guard pipeline != nil else { return }
        let owner = "embedding:\(modelName)"
        await MetalGate.shared.enterModelTeardown(model: owner)
        pipeline = nil
        await MetalGate.shared.exitModelTeardown(model: owner)
    }

    public func embed(texts: [String]) async throws -> [[Float]] {
        let pipeline = try await pipeline()
        return try await pipeline.embed(texts: texts)
    }

    public func embed(text: String) async throws -> [Float] {
        let pipeline = try await pipeline()
        return try await pipeline.embed(text: text)
    }

    private func pipeline() async throws -> Model2VecStaticEmbeddingPipeline {
        if let pipeline {
            return pipeline
        }
        let directory = try resolveModelDirectory()
        let loaded = try await Model2VecStaticEmbeddingPipeline.load(
            from: directory,
            using: tokenizerLoader
        )
        pipeline = loaded
        return loaded
    }

    private func resolveModelDirectory() throws -> URL {
        guard let directory = directory ?? Self.locateModelDirectory(modelName: modelName) else {
            throw VMLXModel2VecEmbedderError.modelNotFound(modelName)
        }
        return directory
    }

    /// Non-throwing resolution shared by the loader and by availability
    /// probes (e.g. `EmbeddingService.ensureModelPresent()`). Returns the
    /// usable model directory from the env override, the copy bundled with
    /// OsaurusCore, Osaurus's configured models directory, `~/models`, or the
    /// Hugging Face cache, or `nil` when no usable copy exists locally.
    public static func locateModelDirectory(modelName: String) -> URL? {
        locateModelDirectory(
            modelName: modelName,
            modelsDirectory: DirectoryPickerService.effectiveModelsDirectory(),
            environment: ProcessInfo.processInfo.environment,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            bundledDirectory: bundledModelDirectory(modelName: modelName)
        )
    }

    /// The copy shipped in OsaurusCore's resource bundle
    /// (`EmbeddingModels/<repo>`), when it is present and complete.
    public static func bundledModelDirectory(modelName: String) -> URL? {
        let repoName = modelName.split(separator: "/").last.map(String.init) ?? modelName
        guard let url = Bundle.module.url(forResource: repoName, withExtension: nil),
            isUsableModelDirectory(url)
        else { return nil }
        return url
    }

    /// Pure resolution core used by tests to prove every supported storage
    /// layout without mutating process-wide environment or bookmark state.
    ///
    /// The bundled copy outranks every on-disk copy: persisted vector indexes
    /// are only valid for the exact weights they were built with.
    static func locateModelDirectory(
        modelName: String,
        modelsDirectory: URL,
        environment: [String: String],
        homeDirectory: URL,
        bundledDirectory: URL? = nil
    ) -> URL? {
        if let override = environment["OSAURUS_EMBEDDING_MODEL_DIR"], !override.isEmpty {
            let url = URL(fileURLWithPath: override, isDirectory: true)
            if isUsableModelDirectory(url) {
                return url
            }
        }

        if let bundledDirectory, isUsableModelDirectory(bundledDirectory) {
            return bundledDirectory
        }

        let repoName = modelName.split(separator: "/").last.map(String.init) ?? modelName
        var candidates: [URL] = []

        // This is the same root used by model downloads, Settings, and
        // `/v1/models`. Downloads normally use `<publisher>/<repo>`, while
        // imported bundles can also live directly under the configured root.
        if modelName.contains("/") {
            candidates.append(
                modelName.split(separator: "/").reduce(modelsDirectory) {
                    $0.appending(component: String($1), directoryHint: .isDirectory)
                }
            )
        }
        candidates.append(modelsDirectory.appending(components: "minishlab", repoName))
        candidates.append(modelsDirectory.appending(component: repoName, directoryHint: .isDirectory))

        let fallbackCandidates = [
            homeDirectory.appending(components: "models", "minishlab--\(repoName)"),
            homeDirectory.appending(components: "models", repoName),
            homeDirectory.appending(components: ".cache", "huggingface", "hub", "models--minishlab--\(repoName)")
                .appending(component: "snapshots"),
        ]
        candidates.append(contentsOf: fallbackCandidates)

        for candidate in candidates {
            if isUsableModelDirectory(candidate) {
                return candidate
            }
            if let snapshot = latestUsableSnapshot(in: candidate) {
                return snapshot
            }
        }

        return nil
    }

    private static func isUsableModelDirectory(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appending(component: "model.safetensors").path)
            && FileManager.default.fileExists(atPath: url.appending(component: "tokenizer.json").path)
            && FileManager.default.fileExists(atPath: url.appending(component: "config.json").path)
    }

    private static func latestUsableSnapshot(in directory: URL) -> URL? {
        guard
            let contents = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return nil
        }

        return
            contents
            .filter(Self.isUsableModelDirectory(_:))
            .sorted { lhs, rhs in
                let leftDate =
                    (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    ?? .distantPast
                let rightDate =
                    (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    ?? .distantPast
                return leftDate > rightDate
            }
            .first
    }
}

public enum VMLXModel2VecEmbedderError: LocalizedError {
    case modelNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let modelName):
            return
                "The embedding model '\(modelName)' that ships with Osaurus is missing from the app bundle. Reinstall Osaurus, or set OSAURUS_EMBEDDING_MODEL_DIR to a minishlab/\(modelName) folder."
        }
    }
}
