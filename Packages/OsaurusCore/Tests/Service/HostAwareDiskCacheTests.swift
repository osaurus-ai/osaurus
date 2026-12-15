import Foundation
import MLXLMCommon
import Testing

@testable import OsaurusCore

struct HostAwareDiskCacheTests {
    @Test func sizeOnlySaveRetainsLoadedModels() {
        let previous = VMLXServerRuntimeSettings()
        var next = previous
        next.cache.blockDisk.maxSizePercent = 0.005
        next.cache.blockDisk.maxSizeGB = nil
        #expect(!ServerController.loadedModelRuntimeInputsRequireRefresh(previous: previous, next: next))
        next.cache.prefix.enabled.toggle()
        #expect(ServerController.loadedModelRuntimeInputsRequireRefresh(previous: previous, next: next))
    }

    @Test func hostAndEngineResolveTheSameCap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = VMLXServerRuntimeSettings()
        for percent in [Double?.none, 0.005, 10] {
            settings.cache.blockDisk.maxSizePercent = percent
            let host = ModelRuntime.diskCacheCap(for: settings.cache, directory: root)
            let engine = settings.cacheCoordinatorConfig(diskCacheDirectory: root)
            #expect(abs(host.capGB - Double(engine.diskCacheMaxGB)) < 0.1)
            #expect(engine.enableDiskCache)
        }
    }

    @Test func onlyTheAutomaticCapIsReResolvedAsFreeSpaceChanges() {
        var cache = VMLXServerCacheSettings()
        cache.blockDisk.maxSizePercent = nil
        cache.blockDisk.maxSizeGB = nil
        cache.legacyDisk.maxSizeGB = nil
        #expect(ModelRuntime.diskCapFollowsFreeSpace(cache))
        var percent = cache
        percent.blockDisk.maxSizePercent = 10
        #expect(!ModelRuntime.diskCapFollowsFreeSpace(percent))
        var gigabytes = cache
        gigabytes.blockDisk.enabled = true
        gigabytes.blockDisk.maxSizeGB = 10
        #expect(!ModelRuntime.diskCapFollowsFreeSpace(gigabytes))
    }

    @Test func automaticCapRefreshIsThrottled() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let interval = ModelRuntime.automaticDiskCapRefreshInterval
        #expect(ModelRuntime.automaticDiskCapRefreshIsDue(last: nil, now: start))
        #expect(!ModelRuntime.automaticDiskCapRefreshIsDue(last: start, now: start.addingTimeInterval(interval - 1)))
        #expect(ModelRuntime.automaticDiskCapRefreshIsDue(last: start, now: start.addingTimeInterval(interval)))
    }

    @Test func automaticCapShrinksWhenFreeSpaceDrops() {
        let gib: Int64 = 1_073_741_824
        let before = DiskCacheCapPolicy.resolve(
            percent: nil, legacyGB: nil, totalBytes: 1_000 * gib, freeBytes: 200 * gib, ownBytes: 40 * gib)
        let after = DiskCacheCapPolicy.resolve(
            percent: nil, legacyGB: nil, totalBytes: 1_000 * gib, freeBytes: 20 * gib, ownBytes: 40 * gib)
        #expect(before.rule == .automatic && after.rule == .automatic)
        #expect(after.capBytes < before.capBytes)
    }

    @Test func disabledReuseStillDisplaysTheConfiguredRoot() {
        var cache = VMLXServerCacheSettings()
        cache.prefix.enabled = false
        cache.blockDisk.directory = "/tmp/custom-ssd-root"
        #expect(ModelRuntime.cacheDiskDirectoryOverride(for: cache) == nil)
        #expect(ModelRuntime.diskCacheDirectoryForDisplay(for: cache).path == "/tmp/custom-ssd-root")
    }

    @Test func disabledReuseKeepsTheLegacyConfiguredRootVisible() {
        var cache = VMLXServerCacheSettings()
        cache.prefix.enabled = false
        cache.pagedKV.enabled = false
        cache.blockDisk.enabled = false
        cache.legacyDisk.enabled = true
        cache.blockDisk.directory = "/tmp/inactive-block-root"
        cache.legacyDisk.directory = "/tmp/legacy-ssd-root"
        #expect(ModelRuntime.cacheDiskDirectoryOverride(for: cache) == nil)
        #expect(ModelRuntime.diskCacheDirectoryForDisplay(for: cache).path == "/tmp/legacy-ssd-root")
    }

    @Test func clearRequiresSaveOnlyWhenTheResolvedDirectoryChanges() {
        var saved = VMLXServerCacheSettings()
        saved.blockDisk.directory = "/tmp/cache-root"
        var draft = saved
        draft.prefix.enabled.toggle()
        draft.blockDisk.maxSizeGB = 1
        #expect(!CacheSection.hasUnsavedDiskCacheDirectory(draft: draft, saved: saved))
        draft.blockDisk.directory = " /tmp/cache-root/ "
        #expect(!CacheSection.hasUnsavedDiskCacheDirectory(draft: draft, saved: saved))
        draft.blockDisk.directory = "/tmp/other-cache-root"
        #expect(CacheSection.hasUnsavedDiskCacheDirectory(draft: draft, saved: saved))
        draft = saved
        draft.pagedKV.enabled = false
        draft.blockDisk.enabled = false
        draft.legacyDisk.enabled = true
        draft.legacyDisk.directory = "/tmp/legacy-cache-root"
        #expect(CacheSection.hasUnsavedDiskCacheDirectory(draft: draft, saved: saved))
    }

    @Test func legacyFallbackKeepsTheSavedSize() {
        var cache = VMLXServerCacheSettings()
        cache.pagedKV.enabled = false
        cache.blockDisk.enabled = false
        cache.legacyDisk.enabled = true
        cache.legacyDisk.maxSizeGB = 0.125
        let cap = ModelRuntime.diskCacheCap(for: cache, directory: FileManager.default.temporaryDirectory)
        #expect(cap.rule == .legacyGB)
        #expect(cap.capGB == 0.125)
    }
}
