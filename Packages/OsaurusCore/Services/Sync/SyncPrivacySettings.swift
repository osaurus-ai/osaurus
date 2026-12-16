//
//  SyncPrivacySettings.swift
//  osaurus
//
//  The Privacy Filter page's four rows from the iPhone (`privacy_settings`): the filter, Skip Code
//  Blocks, Encrypt Chats With Attested Models (in the manage state's `privacy`), and Forget
//  Redactions in Every Conversation. Each goes through the same store the Mac's page writes.
//
//  A phone turns a protection on at once. Turning one off (the filter, encrypted chats, or Skip
//  Code Blocks on, which sends code unscanned) never happens from the phone alone: the person at
//  this Mac confirms it (`SyncMacConfirmation`), and this Mac then says which device did it. On a
//  version 2 account only an Admin device may ask; a Member is refused with why.
//

import Foundation
import os

@MainActor
enum SyncPrivacySettings {
    /// The three switches as they are now.
    static func current() -> SyncDeviceFeedContract.PrivacySettings {
        let config = PrivacyFilterStore.snapshot()
        return .init(
            enabled: config.enabled,
            skipCodeBlocks: config.skipCodeBlocks,
            encryptedChat: OsaurusRouter.isEncryptedChatEnabled
        )
    }

    /// The switches a `setPrivacy` names; one left nil stays as it is.
    struct Change: Equatable, Sendable {
        var enabled: Bool?
        var skipCodeBlocks: Bool?
        var encryptedChat: Bool?

        var isEmpty: Bool { enabled == nil && skipCodeBlocks == nil && encryptedChat == nil }
    }

    /// A protection a phone can't take away by itself.
    enum Protection: String, Equatable, Sendable {
        /// Scrub Personal Data Before Sending to Cloud Providers.
        case filter
        /// Encrypt Chats With Attested Models.
        case encryptedChat
        /// Code blocks scanned (Skip Code Blocks off).
        case codeBlocks
    }

    /// The protections `change` takes away from `current`, most important first: the filter or encrypted chats
    /// turned off, or Skip Code Blocks turned on. Turning one on, or naming one as it already is, takes none.
    static func lowered(_ change: Change, from current: SyncDeviceFeedContract.PrivacySettings) -> [Protection] {
        var out: [Protection] = []
        if change.enabled == false, current.enabled { out.append(.filter) }
        if change.encryptedChat == false, current.encryptedChat { out.append(.encryptedChat) }
        if change.skipCodeBlocks == true, !current.skipCodeBlocks { out.append(.codeBlocks) }
        return out
    }

    enum Plan: Equatable {
        /// Nothing taken away: done now.
        case apply
        /// Takes these away: the person at this Mac confirms first.
        case confirmOnMac([Protection])
        /// Takes protections away, and the device asking may not.
        case refused
    }

    static func plan(
        _ change: Change,
        current: SyncDeviceFeedContract.PrivacySettings,
        requester: SyncRequester?
    ) -> Plan {
        let lowered = lowered(change, from: current)
        guard !lowered.isEmpty else { return .apply }
        return requester?.isTrusted == true ? .confirmOnMac(lowered) : .refused
    }

    /// Changes only the switches `change` names, on the configuration as it is now, so a change made on the Mac
    /// meanwhile stays.
    @discardableResult
    static func apply(_ change: Change) -> SyncDeviceFeedContract.PrivacySettings {
        if change.enabled != nil || change.skipCodeBlocks != nil {
            var config = PrivacyFilterStore.snapshot()
            if let enabled = change.enabled { config.enabled = enabled }
            if let skipCodeBlocks = change.skipCodeBlocks { config.skipCodeBlocks = skipCodeBlocks }
            PrivacyFilterStore.save(config)
        }
        if let encryptedChat = change.encryptedChat { OsaurusRouter.setEncryptedChatEnabled(encryptedChat) }
        return current()
    }

    // MARK: setPrivacy

    /// What `setPrivacy` answers.
    enum Outcome: Equatable {
        case applied(SyncDeviceFeedContract.PrivacySettings)
        /// Waiting on the person at this Mac.
        case confirmOnMac
        /// A device that may not turn protections off.
        case refused
    }

    /// `setPrivacy` from `device` (its name `deviceName`): turning protections on is done now; turning one off asks
    /// the person at this Mac and is done once they allow it, while `device` is still one that may.
    static func request(_ change: Change, device: String?, deviceName: String) -> Outcome {
        let key = confirmationKey(device)
        // A newer ask from the same device stands for what it wants now.
        SyncMacConfirmation.withdraw(key)
        switch plan(change, current: current(), requester: SyncRequester.resolve(device)) {
        case .apply:
            return .applied(apply(change))
        case .refused:
            return .refused
        case .confirmOnMac(let lowered):
            SyncMacConfirmation.ask(
                .init(
                    key: key,
                    title: confirmationTitle(lowered, deviceName: deviceName),
                    message: lowered.map(consequence).joined(separator: " ")
                        + " " + L("Only allow this if you asked for it from that device."),
                    allowTitle: lowered.count == 1 && lowered[0] == .codeBlocks ? L("Turn On") : L("Turn Off"),
                    cancelTitle: L("Don't Allow"),
                    onAllow: { confirmed(change, device: device, deviceName: deviceName) }
                )
            )
            return .confirmOnMac
        }
    }

    /// The person at this Mac allowed it: done if `device` still may, then said on this Mac.
    static func confirmed(_ change: Change, device: String?, deviceName: String) {
        let before = current()
        guard plan(change, current: before, requester: SyncRequester.resolve(device)) != .refused else {
            log.notice("setPrivacy confirmed, but the device may no longer ask; not applied")
            return
        }
        let lowered = lowered(change, from: before)
        apply(change)
        log.notice("setPrivacy from a phone confirmed on this Mac: \(lowered.map(\.rawValue), privacy: .public)")
        guard !lowered.isEmpty else { return }
        notify(
            notice(lowered, deviceName: deviceName),
            L("Confirmed on this Mac. Change it back in Settings, Privacy Filter.")
        )
    }

    /// Says on this Mac which device turned a protection off. Replaced in tests.
    static var notify: @MainActor (String, String) -> Void = { title, message in
        _ = ToastManager.shared.warning(title, message: message)
    }

    static func confirmationKey(_ device: String?) -> String { "privacy:\(device ?? "")" }

    static func confirmationTitle(_ lowered: [Protection], deviceName: String) -> String {
        guard lowered.count == 1 else { return L("\(deviceName) wants to lower your privacy protections") }
        switch lowered[0] {
        case .filter: return L("\(deviceName) wants to turn off the Privacy Filter")
        case .encryptedChat: return L("\(deviceName) wants to turn off encrypted chats")
        case .codeBlocks: return L("\(deviceName) wants to skip code blocks in the Privacy Filter")
        }
    }

    static func consequence(_ protection: Protection) -> String {
        switch protection {
        case .filter: return L("Personal data would no longer be replaced before requests reach cloud providers.")
        case .encryptedChat: return L("Chats with attested models would no longer be encrypted.")
        case .codeBlocks: return L("Code would be sent without being checked for personal data.")
        }
    }

    /// The notice once done: the most important protection taken away, by the device that asked.
    static func notice(_ lowered: [Protection], deviceName: String) -> String {
        switch lowered.first {
        case .encryptedChat: return L("\(deviceName) turned off encrypted chats")
        case .codeBlocks: return L("\(deviceName) turned on Skip Code Blocks")
        case .filter, nil: return L("\(deviceName) turned off the Privacy Filter")
        }
    }

    /// `forgetRedactions`: as the page's Forget button.
    static func forgetRedactions() async {
        await SessionRedactionStore.shared.invalidateAll()
    }

    private static let log = Logger(subsystem: "ai.osaurus", category: "sync.privacy")

    #if DEBUG
        static func _resetForTesting() {
            notify = { title, message in _ = ToastManager.shared.warning(title, message: message) }
        }
    #endif
}
