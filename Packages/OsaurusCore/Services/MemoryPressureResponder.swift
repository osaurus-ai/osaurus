//
//  MemoryPressureResponder.swift
//  osaurus
//
//  Responds to macOS memory-pressure events by proactively freeing app-side
//  caches (warning) and unloading idle model weights (critical), instead of
//  relying solely on NSCache's passive eviction.
//
//  This never refuses loads or applies hidden RAM limits — it only frees
//  reconstructible caches and lease-free models through the existing
//  `ModelRuntime.unload` path, and logs every action so the behavior is
//  observable.
//

import Foundation
import os

public final class MemoryPressureResponder: @unchecked Sendable {
    public static let shared = MemoryPressureResponder()

    private static let log = Logger(subsystem: "com.dinoki.osaurus", category: "MemoryPressure")

    private let queue = DispatchQueue(label: "com.dinoki.osaurus.memory-pressure", qos: .utility)
    private var source: DispatchSourceMemoryPressure?

    public enum Level: Int, Sendable {
        case normal
        case warning
        case critical
    }

    private let levelLock = OSAllocatedUnfairLock(initialState: Level.normal)

    /// The last level macOS reported. Starts at `.normal`.
    public var currentLevel: Level { levelLock.withLock { $0 } }

    private init() {}

    /// Install the memory-pressure handler. Idempotent; called once at launch.
    public func start() {
        queue.sync {
            guard source == nil else { return }
            let src = DispatchSource.makeMemoryPressureSource(
                eventMask: [.normal, .warning, .critical],
                queue: queue
            )
            src.setEventHandler { [weak self] in
                guard let self, let source = self.source else { return }
                let event = source.data
                if event.contains(.critical) {
                    self.levelLock.withLock { $0 = .critical }
                    Self.log.warning("critical memory pressure — freeing caches and idle models")
                    self.respondToWarning()
                    self.respondToCritical()
                } else if event.contains(.warning) {
                    self.levelLock.withLock { $0 = .warning }
                    Self.log.info("memory pressure warning — freeing app caches")
                    self.respondToWarning()
                } else if event.contains(.normal) {
                    self.levelLock.withLock { $0 = .normal }
                    Self.log.info("memory pressure back to normal")
                }
            }
            src.activate()
            source = src
        }
    }

    public func stop() {
        queue.sync {
            source?.cancel()
            source = nil
        }
    }

    /// Warning tier: drop reconstructible UI caches and return MLX's
    /// freed-buffer pool to the allocator. Everything here is re-derived
    /// lazily on next use; nothing user-visible is lost.
    private func respondToWarning() {
        ThreadCache.shared.clear()
        ChatImageCache.shared.removeAll()
        LaTeXRenderer.shared.clearCache()
        SymbolImageCache.clear()
        NativeHeaderView.clearMonogramCache()
        AvatarBitmapRenderer.shared.removeAll()
        clearCodeHighlightCache()
        WorkflowMediaThumbnailCache.removeAll()
        OsaurusDatabaseHandle.releaseCachedPages()
        Task {
            await ModelRuntime.shared.trimFreedBufferCacheUnderMemoryPressure()
        }
    }

    /// Critical tier: additionally release idle (lease-free) model weights
    /// through the normal unload path and purge detection memo caches.
    private func respondToCritical() {
        LocalReasoningCapability.invalidate()
        Task { @MainActor in
            SpeechService.shared.unloadIfIdle()
            TTSService.shared.unloadIfIdle()
        }
        Task {
            await self.unloadIdleAuxiliaryModelsUnderCriticalPressure()
        }
        Task {
            let unloaded = await ModelRuntime.shared.unloadIdleModelsUnderMemoryPressure()
            if unloaded.isEmpty {
                Self.log.info("critical memory pressure: no idle models to unload")
            } else {
                Self.log.warning(
                    "critical memory pressure: unloaded \(unloaded.joined(separator: ", "), privacy: .public)"
                )
            }
        }
    }

    /// Unloads idle auxiliary models across vMLX and TREX (image/video,
    /// embeddings, privacy NER) on `.critical` memory pressure.
    func unloadIdleAuxiliaryModelsUnderCriticalPressure() async {
        if let image = await ImageGenerationService.shared.unloadIfIdle() {
            Self.log.warning("critical memory pressure: unloaded image model \(image, privacy: .public)")
        }
        let unloadedVMLXEmbeddings = await VMLXTransformerEmbedder.unloadAllIdleUnderMemoryPressure()
        if !unloadedVMLXEmbeddings.isEmpty {
            Self.log.warning(
                "critical memory pressure: unloaded vMLX embedding models \(unloadedVMLXEmbeddings.joined(separator: ", "), privacy: .public)"
            )
        }
        #if canImport(TrexLM)
            if let trexImage = await TrexImageVideoBackend.shared.unloadIfIdle() {
                Self.log.warning(
                    "critical memory pressure: unloaded TREX image/video model \(trexImage, privacy: .public)"
                )
            }
            let unloadedEmbeddings = await TrexEmbeddingBackend.shared.unloadIdleModels()
            if !unloadedEmbeddings.isEmpty {
                Self.log.warning(
                    "critical memory pressure: unloaded TREX embedding models \(unloadedEmbeddings.joined(separator: ", "), privacy: .public)"
                )
            }
            let unloadedPrivacy = await TrexPrivacyNERBackend.shared.unloadIfIdle()
            if !unloadedPrivacy.isEmpty {
                Self.log.warning(
                    "critical memory pressure: unloaded TREX privacy NER models \(unloadedPrivacy.map(\.rawValue).joined(separator: ", "), privacy: .public)"
                )
            }
        #endif
    }
}
