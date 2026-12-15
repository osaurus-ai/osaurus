//
//  UpdaterService.swift
//  osaurus
//
//  Created by Terence on 8/21/25.
//

import Foundation
import Sparkle

/// The update stream this install follows (Settings → General → Update Channel).
///
/// Stable and Beta read the GitHub Pages feed; Nightly reads its own feed on
/// the Hugging Face releases dataset, published from every green merge to
/// main (`scripts/release/publish_nightly.sh`). A nightly's build version sorts
/// between the stable it follows and the next one, so leaving Nightly keeps the
/// installed build until the next stable release.
enum UpdateChannel: String, CaseIterable, Sendable {
    case stable
    case beta
    case nightly

    static let defaultsKey = "updateChannel"
    /// The Beta Updates switch this setting replaced; read only when no channel is stored.
    static let legacyBetaKey = "betaUpdatesEnabled"
    static let mainFeedURL = "https://osaurus-ai.github.io/osaurus/appcast-next.xml"
    static let nightlyFeedURL =
        "https://huggingface.co/datasets/OsaurusAI/osaurus-releases/resolve/main/nightly/appcast.xml"

    /// Sparkle channels this choice accepts. Items with no channel are always accepted.
    var sparkleChannels: Set<String> {
        switch self {
        case .stable: ["release"]
        case .beta: ["release", "beta"]
        case .nightly: ["release", "beta", "nightly"]
        }
    }

    var feedURL: String {
        self == .nightly ? Self.nightlyFeedURL : Self.mainFeedURL
    }

    /// Display versions of nightly builds look like `1.0.18-nightly.4312`.
    static func isNightlyBuild(_ appVersion: String?) -> Bool {
        appVersion?.contains("-nightly.") ?? false
    }

    /// The stored choice. With none stored, a Beta Updates user stays on Beta
    /// and a nightly build follows Nightly; everyone else is on Stable.
    static func stored(in defaults: UserDefaults, appVersion: String?) -> UpdateChannel {
        if let raw = defaults.string(forKey: defaultsKey), let channel = UpdateChannel(rawValue: raw) {
            return channel
        }
        if defaults.bool(forKey: legacyBetaKey) { return .beta }
        return isNightlyBuild(appVersion) ? .nightly : .stable
    }

    func store(in defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
        defaults.removeObject(forKey: Self.legacyBetaKey)
    }

    static var appVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }
}

@MainActor
final class UpdaterViewModel: NSObject, ObservableObject, SPUUpdaterDelegate {
    lazy var updaterController: SPUStandardUpdaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: self,
        userDriverDelegate: nil
    )

    // MARK: - Published State for Update Availability
    @Published var updateAvailable: Bool = false
    @Published var availableVersion: String? = nil

    @Published var channel: UpdateChannel {
        didSet {
            guard channel != oldValue else { return }
            channel.store(in: .standard)
            updaterController.updater.resetUpdateCycle()
            NSLog("Sparkle: update channel changed to %@", channel.rawValue)
        }
    }

    override init() {
        self.channel = UpdateChannel.stored(in: .standard, appVersion: UpdateChannel.appVersion)
        super.init()
    }

    /// Opens the Sparkle update UI to check and install updates.
    ///
    /// if a background update session is already in flight (the launch
    /// Task's delayed `checkForUpdatesInBackground`), `SPUUpdater` reports
    /// `canCheckForUpdates == false` and silently drops user initiated
    /// checks. wait briefly for the in-flight session to settle so the
    /// click reliably surfaces the Sparkle dialog on the first try
    func checkForUpdates() {
        let updater = updaterController.updater
        if updater.canCheckForUpdates {
            updaterController.checkForUpdates(nil)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if self.updaterController.updater.canCheckForUpdates {
                    self.updaterController.checkForUpdates(nil)
                    return
                }
            }
        }
    }

    /// Silently checks for updates in the background without showing UI
    func checkForUpdatesInBackground() {
        updaterController.updater.checkForUpdatesInBackground()
    }

    // MARK: - SPUUpdaterDelegate

    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UpdateChannel.stored(in: .standard, appVersion: UpdateChannel.appVersion).sparkleChannels
    }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        UpdateChannel.stored(in: .standard, appVersion: UpdateChannel.appVersion).feedURL
    }

    // MARK: - Verbose Logging Hooks

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        NSLog(
            "Sparkle: didFindValidUpdate version=%@ short=%@",
            item.versionString,
            item.displayVersionString
        )
        let version = item.displayVersionString
        Task { @MainActor in
            self.updateAvailable = true
            self.availableVersion = version
        }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        NSLog("Sparkle: didNotFindUpdate")
        Task { @MainActor in
            self.updateAvailable = false
            self.availableVersion = nil
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let nsErr = error as NSError
        NSLog(
            "Sparkle: didAbortWithError domain=%@ code=%ld desc=%@ userInfo=%@",
            nsErr.domain,
            nsErr.code,
            nsErr.localizedDescription,
            nsErr.userInfo as NSDictionary
        )
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError {
            NSLog(
                "Sparkle: underlyingError domain=%@ code=%ld desc=%@ userInfo=%@",
                underlying.domain,
                underlying.code,
                underlying.localizedDescription,
                underlying.userInfo as NSDictionary
            )
        }
    }

    nonisolated func updater(
        _ updater: SPUUpdater,
        willDownloadUpdate item: SUAppcastItem,
        with request: NSMutableURLRequest
    ) {
        NSLog(
            "Sparkle: willDownloadUpdate version=%@ url=%@",
            item.versionString,
            request.url?.absoluteString ?? "nil"
        )
    }

    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        NSLog("Sparkle: didDownloadUpdate version=%@", item.versionString)
    }

    nonisolated func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
        NSLog("Sparkle: willExtractUpdate version=%@", item.versionString)
    }

    nonisolated func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        NSLog("Sparkle: didExtractUpdate version=%@", item.versionString)
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        NSLog("Sparkle: willInstallUpdate version=%@", item.versionString)
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishInstallingUpdate item: SUAppcastItem) {
        NSLog("Sparkle: didFinishInstallingUpdate version=%@", item.versionString)
    }
}
