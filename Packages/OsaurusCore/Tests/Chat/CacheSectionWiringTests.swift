//
//  CacheSectionWiringTests.swift
//  OsaurusCoreTests
//
//  Source-coverage for the Clear SSD Cache control.
//
//  The indexed purge is executed by SafeDiskCachePurgeTests using real
//  SQLite indexes and payload files, including linked companion payloads. What
//  that cannot cover is whether the button in Settings is actually connected to
//  it — a button wired to nothing compiles, renders, and does nothing, which is
//  the exact shape of the decode-path defect earlier in this campaign (vmlx
//  populated nativeMTPStats every turn and the app never read it).
//
//  This is deliberately source-coverage rather than a UI-driven test: the
//  Settings window cannot be driven reliably in this harness, and a wiring
//  assertion that only passes when someone can click is a wiring assertion that
//  silently stops running.
//

import XCTest

final class CacheSectionWiringTests: XCTestCase {
    /// Cache pressure is never announced in the chat: no card, no poller, no
    /// suppression preference. The state stays where the user goes looking
    /// for it — the context-budget popover and Live Activity.
    func testNoCachePressurePopupInTheChat() throws {
        let src = try source("Views/Chat/FloatingInputCard.swift")
        XCTAssertFalse(src.contains("ssd-quota-warning"))
        XCTAssertFalse(src.contains("ssdQuotaWarningRow"))
        XCTAssertFalse(src.contains("DiskCacheQuotaNotices"))
        XCTAssertFalse(src.contains("DiskCacheQuotaNoticeSuppression"))
        // The popover's disk-cache row is still fed by the runtime's snapshots.
        XCTAssertTrue(src.contains("matching: settings.cache, modelName: model, session: session"))
        let cache = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertFalse(cache.contains("Show SSD Cache Capacity Notices"))
    }

    func testMTPBannerPreservesIndividualButtonAccessibility() throws {
        let src = try source("Views/Chat/FloatingInputCard.swift")
        XCTAssertTrue(src.contains(".accessibilityElement(children: .contain)"))
        XCTAssertTrue(src.contains(".accessibilityLabel(Text(verbatim: advisory.shortLabel))"))
    }

    private func source(_ relativePath: String) throws -> String {
        // Tests/Chat/... -> package root
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The button must call the purge, not merely exist.
    func testClearButtonCallsClearDiskCaches() throws {
        let src = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertTrue(src.contains("Clear SSD Cache"), "the control is missing entirely")
        XCTAssertTrue(
            src.contains("await ModelRuntime.shared.clearDiskCaches()"),
            "Clear SSD Cache is not wired to the purge"
        )
    }

    /// It must report the outcome. A purge that silently does nothing — because
    /// no model was resident and the sweep found no files — is indistinguishable
    /// from a working one without a result line.
    func testClearButtonReportsItsOutcome() throws {
        let src = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertTrue(src.contains("result.reclaimedBytes"), "outcome is not read")
        XCTAssertTrue(src.contains("Cleared %@"), "no success summary")
        XCTAssertTrue(src.contains("Cache was already empty"), "no empty-cache summary")
    }

    /// Guards against double-firing a destructive action while it runs.
    func testClearButtonDisablesItselfWhileRunning() throws {
        let src = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertTrue(src.contains("isClearingDiskCache = true"))
        XCTAssertTrue(src.contains(".disabled(isClearingDiskCache || hasUnsavedDiskCacheDirectory)"))
    }

    /// The purge must serialize with runtime cache IO and use indexed ownership.
    /// This source check complements the executable purge tests and native UI proof.
    func testPurgeUsesSerializedIndexedOwnership() throws {
        let src = try source("Services/ModelRuntime.swift")
        XCTAssertTrue(src.contains("MLXCacheIOLock.withSerializedMLXCacheIO"), "does not use the locked path")
        XCTAssertTrue(
            src.contains("SafeDiskCachePurge.stageClear(directory: root)")
                || src.contains("SafeDiskCachePurge.clear(directory: root)"),
            "does not use indexed ownership"
        )
        XCTAssertTrue(
            src.contains("SafeDiskCachePurge.unlinkStaged"),
            "staged .evict.rm payloads must be unlinked off-lock after MLXCacheIOLock releases"
        )
        XCTAssertTrue(
            src.contains("clearedWithoutResidentModel"),
            "the no-resident-model case is not reported back to the caller"
        )
    }

    /// The footer readout must measure the CONFIGURED cache directory. Reading
    /// the default path while a custom Disk Cache Directory is set reports a
    /// plausible number about the wrong folder — found live, fixed, pinned here.
    func testFooterMeasuresTheConfiguredCacheDirectory() throws {
        let src = try source("Views/Chat/FloatingInputCard.swift")
        XCTAssertTrue(
            src.contains("ModelRuntime.cacheDiskDirectoryOverride(for: settings.cache)"),
            "footer ignores a configured Disk Cache Directory"
        )
        XCTAssertFalse(
            src.contains("usedBytes: OsaurusPaths.diskKVCacheUsageBytes()"),
            "footer reverted to the hardcoded default cache path"
        )
    }

    /// The size control must edit the PERCENT, not the legacy GB field.
    ///
    /// The cap auto-sized to 10% of the disk while the control still asked for
    /// gigabytes — two units for one idea, which is the confusion this change
    /// exists to remove. Binding back to `maxSizeGB` would restore it, and the
    /// field is now nil on every migrated install so the box would also read
    /// empty while a real cap was in force.
    func testSizeControlEditsThePercentNotGigabytes() throws {
        let src = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertTrue(
            src.contains("value: diskCachePercentBinding"),
            "the size control is not bound to the percent"
        )
        XCTAssertFalse(
            src.contains("$draft.cache.blockDisk.maxSizeGB"),
            "the control reverted to editing gigabytes"
        )
        XCTAssertTrue(src.contains("Disk Cache Size (% of disk)"), "label still says GB")
    }

    /// The "≈ X GB" readout must come from the engine's own resolver. A second
    /// estimate in the UI can disagree with the cap actually enforced, and the
    /// user has no way to tell which one is real.
    func testResolvedSizeLabelUsesTheEngineResolver() throws {
        let src = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertTrue(
            src.contains("ModelRuntime.diskCacheCap("),
            "the readout does not use the resolver the coordinator uses"
        )
        XCTAssertTrue(src.contains("diskCacheResolution = resolution"))
    }

    /// Diagnostics must not report `null` for a cache that has a real cap.
    /// `maxSizeGB` is nil on every migrated install, so reporting it raw would
    /// say "no limit" while a limit was being enforced.
    func testDiagnosticsReportTheResolvedCapNotTheStaleField() throws {
        let src = try source("Networking/HTTPHandler.swift")
        XCTAssertTrue(src.contains("\"block_disk_max_size_percent\""))
        XCTAssertTrue(
            src.contains("\"block_disk_max_size_gb\": ModelRuntime.diskCacheCap("),
            "diagnostics still report the raw stored field"
        )
    }

    /// The row must survive an idle chat. Gating it on a resident model's cap
    /// made the whole readout vanish with nothing loaded.
    func testFooterFallsBackWhenNoModelIsResident() throws {
        let src = try source("Views/Chat/FloatingInputCard.swift")
        XCTAssertTrue(src.contains("DiskCacheVolumeSnapshot.read(directory: dir)"))
        XCTAssertTrue(
            src.contains("diskCache.usedBytes > 0 || diskCache.maxBytes > 0"),
            "the section is gated such that it disappears without a cap"
        )
    }

    /// The readout must show the cap the ENGINE enforces, not the share in
    /// isolation.
    ///
    /// Both labels must use the same resolver as the live coordinator so
    /// Automatic, explicit choices and unavailable volume readings agree.
    func testReadoutsUseTheSharedQuotaResolver() throws {
        for path in [
            "Views/Settings/ServerSettings/CacheSection.swift",
            "Views/Chat/FloatingInputCard.swift",
        ] {
            let src = try source(path)
            XCTAssertTrue(
                src.contains("ModelRuntime.diskCacheCap("),
                "\(path) bypasses the shared quota resolver"
            )
            XCTAssertTrue(
                src.contains("ModelRuntime.diskCacheDirectoryForDisplay("),
                "\(path) does not resolve the selected cache volume"
            )
        }
    }

    /// An oversized explicit choice produces an advisory, not a hidden clamp.
    func testUnavailableSpaceIsAnAdvisoryInsteadOfAHiddenCeiling() throws {
        let src = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertFalse(src.contains("limited to 25%%"))
        XCTAssertTrue(src.contains("result.exceedsAvailableSpace"))
        XCTAssertTrue(src.contains("hasDiskSpaceWarning ? theme.status.error.foreground"))
    }

    /// The share field must not be formatted to one decimal place.
    ///
    /// Found by typing into the running app: with `%.1f`, 0.005 was rewritten
    /// to 0.0 before saving. The stored 0 then failed the resolver's
    /// `percent > 0` check and fell back to the 10% auto share — so asking for
    /// ~190 MB silently produced 372 GB while the label read "0%". A share is
    /// meaningful well below a tenth of a percent on a multi-terabyte disk.
    func testShareFieldPreservesSmallValues() throws {
        let src = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertFalse(
            src.contains("value: $draft.cache.blockDisk.maxSizePercent,\n                format: \"%.1f\""),
            "the share field truncates small values to one decimal place"
        )
        XCTAssertTrue(src.contains("format: \"%g\""), "share field lost its precision-preserving format")
    }

    /// A non-positive stored share is not honoured by the resolver, so the
    /// label must show the share actually in effect rather than echoing the
    /// field. Otherwise it prints "0% ... = 372.2 GB", which contradicts
    /// itself and hides which number is real.
    func testLabelShowsTheShareActuallyInEffect() throws {
        let src = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertTrue(
            src.contains("switch result.rule"),
            "the label echoes the raw field and can print a share nothing enforces"
        )
    }

    /// Compressed In-RAM KV codecs (FP8 / TurboQuant) are strictly opt-in and only allowed when
    /// the user enables In-RAM Cache; turning In-RAM Cache off must reset them back to engineSelected,
    /// while Engine Selected (INT8), INT8, and Native FP16 remain selectable in SSD mode.
    func testLiveKVCodecIsGatedOnInRAMCache() throws {
        let src = try source("Views/Settings/ServerSettings/CacheSection.swift")
        XCTAssertTrue(
            src.contains("draft.cache.prefix.enabled && draft.cache.pagedKV.enabled"),
            "liveKVCodecControls must gate on In-RAM Cache (prefix.enabled && pagedKV.enabled)"
        )
        XCTAssertTrue(
            src.contains("inRAMCacheEnabled || (codec != .fp8 && codec != .turboQuant)"),
            "FP8 / TurboQuant codecs must stay gated on In-RAM Cache while INT8/Native remain selectable in SSD mode"
        )
        XCTAssertTrue(
            src.contains("draft.cache.liveKVCodec == .fp8 || draft.cache.liveKVCodec == .turboQuant"),
            "turning In-RAM Cache off must auto-reset FP8 / TurboQuant back to engineSelected"
        )
    }
}
