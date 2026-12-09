//
//  DirectoryPickerService.swift
//  osaurus
//
//  Created by Kamil Andrusz on 8/22/25.
//

import Foundation
import SwiftUI

/// Service for managing user-selected directory access with security-scoped bookmarks
@MainActor
public final class DirectoryPickerService: ObservableObject {
    static let shared = DirectoryPickerService()

    @Published var selectedDirectory: URL?
    @Published var hasValidDirectory: Bool = false

    private let bookmarkKey = "ModelDirectoryBookmark"
    private let defaults: UserDefaults
    private let sharedDefaults: UserDefaults?
    private let publishBookmarkCache: (URL?) -> Void
    private let directoryChanged: () -> Void
    private var securityScopedResource: URL?

    // MARK: - Bookmark URL Cache (in-memory, avoids expensive IPC)
    private static nonisolated let cacheLock = NSLock()
    private static nonisolated(unsafe) var cachedBookmarkURL: URL?
    private static nonisolated(unsafe) var cacheInitialized = false

    /// Memoized result of `defaultModelsDirectory()`. Resolving the default
    /// location scans `~/MLXModels` and the legacy `~/Documents/MLXModels` for
    /// visible contents, so without this cache every SwiftUI body that touched
    /// a model's `isVLM`/`isDownloaded` (which resolve through here when no
    /// bookmark is set) paid for a fresh directory enumeration per row, on the
    /// main thread, during layout. Cleared alongside the bookmark cache.
    private static nonisolated(unsafe) var cachedDefaultDirectory: URL?

    /// Process-local models-directory override for hermetic harnesses
    /// (OsaurusEvals). The eval process isolates every `~/.osaurus` store, but
    /// the models directory lives OUTSIDE that root — without this override a
    /// model-issued `osaurus_config` models prune deletes the user's REAL
    /// weights (observed 2026-08-22: a DefaultAgent lane wiped installed
    /// models from `~/MLXModels`). Precedence: an explicit `OSU_MODELS_DIR`
    /// env override still wins (the harness only sets this when env is unset);
    /// the saved bookmark and defaults come after.
    private static nonisolated(unsafe) var processOverrideDirectory: URL?

    /// Set (or clear) the process-local models-directory override. Clears the
    /// memoized default so resolution cannot serve a pre-override answer.
    public nonisolated static func setProcessModelsDirectoryOverride(_ url: URL?) {
        cacheLock.lock()
        processOverrideDirectory = url
        cachedDefaultDirectory = nil
        cacheGeneration &+= 1
        cacheLock.unlock()
    }

    private nonisolated static func processModelsDirectoryOverride() -> URL? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return processOverrideDirectory
    }

    /// Bumped by every cache write, so a resolution that raced one doesn't
    /// store its older answer over it.
    private static nonisolated(unsafe) var cacheGeneration: UInt64 = 0

    nonisolated private static func invalidateCache() {
        cacheLock.lock()
        cachedBookmarkURL = nil
        cachedDefaultDirectory = nil
        cacheInitialized = false
        cacheGeneration &+= 1
        cacheLock.unlock()
    }

    nonisolated private static func getCachedBookmarkURL() -> URL? {
        cacheLock.lock()
        if cacheInitialized {
            let result = cachedBookmarkURL
            cacheLock.unlock()
            return result
        }
        let generation = cacheGeneration
        cacheLock.unlock()

        // Resolution is IPC that can wait on the main thread, so it runs
        // outside `cacheLock`: a main-thread caller blocked on the lock would
        // otherwise deadlock against it.
        let resolved = resolveBookmark(UserDefaults.standard.data(forKey: "ModelDirectoryBookmark"))

        cacheLock.lock()
        defer { cacheLock.unlock() }
        if cacheInitialized { return cachedBookmarkURL }
        guard cacheGeneration == generation else { return resolved }
        cachedBookmarkURL = resolved
        cacheInitialized = true
        return resolved
    }

    nonisolated private static func resolveBookmark(_ bookmarkData: Data?) -> URL? {
        guard let bookmarkData else { return nil }
        var isStale = false
        // Try security-scoped resolution first
        if let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ), !isStale {
            return url
        }

        // Fallback: resolve without security scope (works for non-sandboxed apps
        // when the security-scoped bookmark becomes stale, e.g. after volume remount)
        return try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }

    nonisolated private static func updateCache(with url: URL) {
        cacheLock.lock()
        cachedBookmarkURL = url
        cacheInitialized = true
        cacheGeneration &+= 1
        cacheLock.unlock()
    }

    private convenience init() {
        self.init(
            defaults: .standard,
            sharedDefaults: UserDefaults(suiteName: "group.com.osaurus.shared"),
            publishBookmarkCache: { url in
                if let url { Self.updateCache(with: url) } else { Self.invalidateCache() }
            },
            directoryChanged: {
                ModelManager.invalidateLocalModelsCache()
                Self.refreshStoragePathOffMain()
                NotificationCenter.default.post(name: .localModelsChanged, object: nil)
            }
        )
        Self.refreshStoragePathOffMain()
    }

    /// Resolve the effective models directory off the main thread, then hand
    /// the path to `SystemMonitorService` on the main actor.
    ///
    /// Without a saved bookmark, resolution enumerates `~/MLXModels` and the
    /// legacy `~/Documents/MLXModels`; on iCloud-synced or TCC-gated
    /// `~/Documents` that `open()` can block for seconds. `shared` is first
    /// touched from `applicationDidFinishLaunching`, so doing this inline
    /// froze launch (APPLE-MACOS-4DS).
    private static func refreshStoragePathOffMain() {
        storagePathRefreshToken &+= 1
        let token = storagePathRefreshToken
        Task.detached(priority: .utility) {
            let path = Self.effectiveModelsDirectory().path
            await MainActor.run {
                // A newer refresh (e.g. a directory change) supersedes this one.
                guard token == Self.storagePathRefreshToken else { return }
                SystemMonitorService.shared.updateStoragePath(path)
            }
        }
    }

    /// Main-actor counter so only the latest storage-path refresh publishes.
    private static var storagePathRefreshToken: UInt64 = 0

    /// Injected stores and side-effect sinks keep directory-selection tests out
    /// of the user's app and shared CLI preferences.
    init(
        defaults: UserDefaults,
        sharedDefaults: UserDefaults?,
        publishBookmarkCache: @escaping (URL?) -> Void,
        directoryChanged: @escaping () -> Void
    ) {
        self.defaults = defaults
        self.sharedDefaults = sharedDefaults
        self.publishBookmarkCache = publishBookmarkCache
        self.directoryChanged = directoryChanged
        loadSavedDirectory()
    }

    /// Publish the same selection to UI, the app cache and the CLI's plain
    /// path fallback. An environment override remains a resolver concern and
    /// must never replace this persisted user selection.
    private func publishSelection(_ url: URL?) {
        selectedDirectory = url
        hasValidDirectory = url != nil
        if let url {
            sharedDefaults?.set(url.path, forKey: "modelsDirectoryPath")
        } else {
            sharedDefaults?.removeObject(forKey: "modelsDirectoryPath")
        }
        publishBookmarkCache(url)
    }

    /// Load previously saved directory from security-scoped bookmark.
    private func loadSavedDirectory() {
        guard let bookmarkData = defaults.data(forKey: bookmarkKey) else {
            // No app selection is not proof that a shared CLI fallback is
            // invalid. Reset and a malformed existing bookmark clear it.
            publishBookmarkCache(nil)
            return
        }

        var isStale = false
        let scopedURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        let url: URL?
        if let scopedURL, !isStale {
            url = scopedURL
        } else {
            // Non-sandboxed apps and remounted volumes may resolve only the
            // ordinary bookmark. Preserve that existing fallback contract.
            var fallbackStale = false
            url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &fallbackStale
            )
        }
        guard let url else {
            defaults.removeObject(forKey: bookmarkKey)
            publishSelection(nil)
            return
        }
        if url.startAccessingSecurityScopedResource() {
            securityScopedResource = url
        }
        publishSelection(url)
    }

    /// Present directory picker and save selection
    @MainActor func selectDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = L("Choose Models Directory")
        panel.message = L("Select a directory where MLX models will be stored")

        Task { @MainActor in
            guard await panel.beginModal() == .OK, let url = panel.url else {
                return
            }

            saveDirectory(url)
        }
    }

    /// Both native pickers enter the same bookmark/selection transaction.
    @MainActor func saveDirectoryFromFilePicker(_ url: URL) {
        saveDirectory(url)
    }

    /// Save directory selection with security-scoped bookmark. A false scope
    /// result is normal in a non-sandboxed app; require actual directory read
    /// access before accepting that fallback. Failed saves retain the old state.
    private func saveDirectory(_ url: URL) {
        let scopedAccess = url.startAccessingSecurityScopedResource()
        if !scopedAccess {
            guard (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil
            )) != nil else {
                print("Failed to access selected models directory")
                return
            }
        }

        do {
            let bookmarkData: Data
            do {
                bookmarkData = try url.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            } catch {
                guard !scopedAccess else { throw error }
                bookmarkData = try url.bookmarkData(
                    options: [], includingResourceValuesForKeys: nil, relativeTo: nil
                )
            }

            // Commit only after access and bookmark creation succeed. The new
            // scope was acquired once, and the prior scope is released once.
            securityScopedResource?.stopAccessingSecurityScopedResource()
            securityScopedResource = scopedAccess ? url : nil
            defaults.set(bookmarkData, forKey: bookmarkKey)
            publishSelection(url)
            notifyModelsDirectoryChanged()
        } catch {
            if scopedAccess { url.stopAccessingSecurityScopedResource() }
            print("Failed to create security-scoped bookmark: \(error)")
        }
    }

    /// Get the effective models directory (user-selected or default)
    /// This method is thread-safe for use from any context.
    /// Uses cached bookmark URL to avoid expensive IPC calls on every access.
    nonisolated var effectiveModelsDirectory: URL {
        // Use the static method which leverages the cache
        return Self.effectiveModelsDirectory()
    }

    /// Whether a directory exists and holds at least one visible entry.
    /// Hidden bookkeeping files (`.DS_Store`, etc.) don't count, so a
    /// folder that only ever held a `.DS_Store` reads as empty. Used to
    /// prefer a populated models location over an empty one.
    nonisolated private static func directoryHasVisibleContents(_ url: URL) -> Bool {
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        else { return false }
        return !entries.isEmpty
    }

    /// Get the default models directory (without user bookmark).
    ///
    /// Memoized: the underlying resolution enumerates two candidate folders to
    /// prefer a populated location, which is too expensive to repeat on every
    /// access (model-list rendering can ask hundreds of times per frame). The
    /// answer only changes when the directory is reset, which clears the cache.
    nonisolated static func defaultModelsDirectory() -> URL {
        cacheLock.lock()
        if let cached = cachedDefaultDirectory {
            cacheLock.unlock()
            return cached
        }
        let generation = cacheGeneration
        cacheLock.unlock()

        let resolved = resolveDefaultModelsDirectory()

        // Resolution can now run on a background task (see
        // `refreshStoragePathOffMain`) concurrently with a reset, override
        // or bookmark change. Only memoize if no cache write/invalidation
        // happened meanwhile, so a stale answer can't outlive the change.
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = cachedDefaultDirectory { return cached }
        if cacheGeneration == generation {
            cachedDefaultDirectory = resolved
        }
        return resolved
    }

    /// Compute the default models directory by scanning the candidate folders.
    /// Callers should go through `defaultModelsDirectory()` so the result is
    /// cached; this performs the filesystem work on every invocation.
    nonisolated private static func resolveDefaultModelsDirectory() -> URL {
        let fileManager = FileManager.default
        if let override = modelsDirectoryEnvironmentOverride() {
            return override
        }
        if let override = processModelsDirectoryOverride() {
            return override
        }
        let homeURL = fileManager.homeDirectoryForCurrentUser
        let newDefault = homeURL.appendingPathComponent("MLXModels")
        let documentsPath = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        let oldDefault = documentsPath.appendingPathComponent("MLXModels")

        // Prefer a location that actually holds models. A newer build (or
        // the directory picker) can leave an empty `~/MLXModels` behind,
        // which used to shadow a populated legacy `~/Documents/MLXModels`
        // and make already-downloaded models look missing after an update.
        if directoryHasVisibleContents(newDefault) { return newDefault }
        if directoryHasVisibleContents(oldDefault) { return oldDefault }

        // Neither holds models — keep the historical preference order:
        // an existing (if empty) new default, then legacy, then new default.
        if fileManager.fileExists(atPath: newDefault.path) { return newDefault }
        if fileManager.fileExists(atPath: oldDefault.path) { return oldDefault }
        return newDefault
    }

    /// Nonisolated static resolver that respects the saved bookmark when present.
    /// Falls back to env var and defaults when no valid bookmark exists.
    /// Uses cached bookmark URL to avoid expensive IPC calls on every access.
    public nonisolated static func effectiveModelsDirectory() -> URL {
        // Test/live-proof runs may need to point at a specific model root even
        // when the user's app has a saved bookmark. Treat an explicit env
        // override as stronger than persisted UI state so probes are
        // deterministic and do not accidentally scan a stale volume.
        if let override = modelsDirectoryEnvironmentOverride() {
            return override
        }

        // Hermetic-harness override beats persisted UI state (bookmark) for
        // the same reason the env override does, but never beats an explicit
        // env choice from the caller.
        if let override = processModelsDirectoryOverride() {
            return override
        }

        // Use cached bookmark URL to avoid expensive IPC
        if let cachedURL = getCachedBookmarkURL() {
            return cachedURL
        }

        // Fallback precedence matches instance property
        return defaultModelsDirectory()
    }

    nonisolated private static func modelsDirectoryEnvironmentOverride() -> URL? {
        guard
            let raw = ProcessEnvironment.value("OSU_MODELS_DIR")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }
        return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Reset directory selection
    @MainActor func resetDirectory() {
        securityScopedResource?.stopAccessingSecurityScopedResource()
        securityScopedResource = nil
        defaults.removeObject(forKey: bookmarkKey)
        publishSelection(nil)
        notifyModelsDirectoryChanged()
    }

    /// Notify the rest of the app that the models directory changed.
    private func notifyModelsDirectoryChanged() {
        directoryChanged()
    }

    deinit {
        securityScopedResource?.stopAccessingSecurityScopedResource()
    }
}
