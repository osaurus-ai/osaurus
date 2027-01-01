//
//  SyncEarlierVersion.swift
//  osaurus
//
//  Back to the version of Osaurus that ran before the chats were updated: its
//  installer is downloaded first, then the copy from before the update goes
//  back in place, then the installer opens and Osaurus quits. If the download
//  fails, nothing has changed.
//

import AppKit
import Foundation
import OsaurusSync
import os

enum SyncEarlierVersion {
    private static let log = Logger(subsystem: "ai.osaurus", category: "sync")
    static let releasesPage = URL(string: "https://github.com/osaurus-ai/osaurus/releases")!

    struct Installer: Equatable, Sendable {
        /// As the About window shows it: `1.0.25`, or `1.0.26-nightly.3542`.
        let version: String
        let url: URL
        var fileName: String { "Osaurus-\(version).dmg" }
    }

    /// The installer of a build, by its `CFBundleVersion`: three numbers for a release, and a fourth for
    /// a nightly, which is named after the next release (`scripts/release/nightly.py`).
    static func installer(forBuild build: String?) -> Installer? {
        guard let numbers = build?.split(separator: ".", omittingEmptySubsequences: false).map({ Int($0) }),
            !numbers.contains(nil)
        else { return nil }
        let n = numbers.compactMap { $0 }
        switch n.count {
        case 3:
            let version = "\(n[0]).\(n[1]).\(n[2])"
            return Installer(
                version: version,
                url: URL(string: "https://github.com/osaurus-ai/osaurus/releases/download/\(version)/Osaurus-\(version).dmg")!)
        case 4:
            let version = "\(n[0]).\(n[1]).\(n[2] + 1)-nightly.\(n[3])"
            return Installer(
                version: version,
                url: URL(string: "https://huggingface.co/datasets/OsaurusAI/osaurus-releases/resolve/main/nightly/Osaurus-\(version).dmg")!)
        default:
            return nil
        }
    }

    /// The one that ran before the update; nil if that isn't known.
    static var previous: Installer? { installer(forBuild: SyncBuildHistory.buildBeforeUpdate()) }

    /// The last release from before the chats' new format. Releases up to 1.0.21 can't open what a later nightly left.
    private static let lastReleaseBefore = "1.0.25"

    /// What can stand in for `build`, best first. Nightlies are removed after a while, so after one comes the
    /// release it was made from, or `lastReleaseBefore` if that is newer. Releases stay.
    static func installers(forBuild build: String?) -> [Installer] {
        var release = build?.split(separator: ".").prefix(3).joined(separator: ".")
        if let made = release, SyncBuildHistory.isNewer(lastReleaseBefore, than: made) { release = lastReleaseBefore }
        var found: [Installer] = []
        for candidate in [build, release] {
            if let installer = installer(forBuild: candidate), !found.contains(installer) { found.append(installer) }
        }
        return found
    }

    /// The first one that is still published; nil if none is. Where that can't be told, as without a connection, it
    /// counts as published, and the download says what is wrong.
    static func available(
        forBuild build: String? = SyncBuildHistory.buildBeforeUpdate(),
        status: @Sendable (URL) async -> Int? = { await SyncEarlierVersion.status(of: $0) }
    ) async -> Installer? {
        for installer in installers(forBuild: build) {
            let code = await status(installer.url)
            if code != 404, code != 410 { return installer }
            log.notice("\(installer.version, privacy: .public) isn't published anymore")
        }
        return nil
    }

    static func status(of url: URL) async -> Int? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "HEAD"
        let response = try? await URLSession.shared.data(for: request).1
        return (response as? HTTPURLResponse)?.statusCode
    }

    enum Failure: LocalizedError {
        case download
        /// Removed since `available` looked; the next try finds another.
        case gone

        var errorDescription: String? {
            switch self {
            case .download:
                L("The earlier version couldn't be downloaded. Nothing changed. Check your connection and try again.")
            case .gone:
                L("The earlier version isn't available to download anymore. Nothing changed.")
            }
        }
    }

    /// Downloads to the Downloads folder. Marked as downloaded, so macOS checks its signature when it opens.
    static func download(_ installer: Installer) async throws -> URL {
        let (temporary, response): (URL, URLResponse)
        do {
            (temporary, response) = try await URLSession.shared.download(from: installer.url)
        } catch {
            log.error("the earlier version didn't download: \(error.localizedDescription, privacy: .public)")
            throw Failure.download
        }
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200 else { throw status == 404 ? Failure.gone : Failure.download }
        let folder = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let target = folder.appendingPathComponent(installer.fileName)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temporary, to: target)
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "Osaurus",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineDataURLKey as String: installer.url,
        ]
        var marked = target
        try marked.setResourceValues(values)
        return target
    }

    /// Keeps the earlier version from offering this build again. Sparkle skips it and older ones, and still
    /// offers a newer one.
    static func skipThisBuild(in defaults: UserDefaults = .standard, build: String? = SyncBuildHistory.currentBuild) {
        guard let build else { return }
        defaults.set(build, forKey: "SUSkippedVersion")
    }

    /// Before the installer covers it, since Osaurus quits right after.
    @MainActor
    private static func sayRemovalsMayBeUndone() {
        let alert = NSAlert()
        alert.messageText = L("Check who is in your shared chats")
        alert.informativeText = L("Someone who left or was removed since the update may be back in. In the earlier version, look at who is in each shared chat, and remove anyone who shouldn't be there.")
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }

    /// Everything up to quitting, with the installer from `available`, or the page with all of them if there is none.
    /// Throws before anything changed if the download fails, or if the copy can't go back.
    @MainActor
    static func goBack(to installer: Installer?) async throws {
        let file: URL? = if let installer { try await download(installer) } else { nil }
        let everyoneOutStaysOut = try await Task.detached(priority: .userInitiated) { try SyncService.shared.goBackToEarlierStore() }.value
        skipThisBuild()
        FeatureTelemetry.syncStoreUpdate(outcome: "went_back", restored: true)
        if !everyoneOutStaysOut { sayRemovalsMayBeUndone() }
        NSWorkspace.shared.open(file ?? releasesPage)
        // The disk image has to be on screen before the app it replaces is gone.
        try? await Task.sleep(for: .seconds(2))
        NSApp.terminate(nil)
    }
}
