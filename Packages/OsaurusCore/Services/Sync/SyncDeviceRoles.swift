//
//  SyncDeviceRoles.swift
//  osaurus
//
//  What a phone's request may do here by the role of the device that signed
//  it (account version 2: Admin or Member; version 1 has no roles), and the
//  confirmation the person at this Mac gives for what a phone can't do alone:
//  turning a privacy protection off (`SyncPrivacySettings`), or a Member
//  raising macOS's folder prompt (`SyncMacFolders`). The confirmation is shown
//  on this Mac only; it never syncs to the phone that asked.
//

import Foundation
import OsaurusSync

/// The device that signed a request, as the account knows it.
enum SyncRequester: Equatable, Sendable {
    case admin
    case member
    /// Version 1: no roles, every device of the person's alike.
    case unroled

    /// `device` among `devices`, by its role. A version 2 device without one reads as a Member. Nil when `device`
    /// isn't a current device of the account (removed since it asked, or still waiting for approval).
    static func of(device: String?, devices: [Device], isVersion2: Bool) -> SyncRequester? {
        guard let device else { return isVersion2 ? .member : .unroled }
        let id = device.lowercased()
        guard let found = devices.first(where: { $0.id.lowercased() == id && !$0.revoked && !$0.pending })
        else { return nil }
        switch found.role {
        case .admin: return .admin
        case .member: return .member
        case nil: return isVersion2 ? .member : .unroled
        }
    }

    /// The live account's view of `device`.
    @MainActor static func live(_ device: String?) -> SyncRequester? {
        of(device: device, devices: SyncService.shared.devices, isVersion2: SyncAccountModel.shared.isVersion2)
    }

    /// How requests are resolved: `live`, replaced in tests.
    @MainActor static var resolve: @MainActor (String?) -> SyncRequester? = { live($0) }

    /// Whether it may ask for a protection off (the Mac still confirms) or raise macOS's folder prompt by itself.
    var isTrusted: Bool { self != .member }
}

/// A question for the person at this Mac on a phone's behalf, one per `key` at a time.
@MainActor
enum SyncMacConfirmation {
    struct Request {
        /// One question per key: asking again replaces it.
        var key: String
        var title: String
        var message: String
        var allowTitle: String
        var cancelTitle: String
        var onAllow: @MainActor () -> Void
        var onDecline: @MainActor () -> Void = {}
    }

    /// Shows `request` on this Mac. Replaced in tests.
    static var present: @MainActor (Request) -> Void = { show($0) }

    /// Questions up, by key, until answered, withdrawn, or put away by another alert.
    private static var asking: Set<String> = []
    private static var shown: [String: (scope: ThemedAlertScope, id: UUID)] = [:]

    static func ask(_ request: Request) {
        withdraw(request.key)
        let key = request.key
        asking.insert(key)
        var request = request
        let allow = request.onAllow
        let decline = request.onDecline
        request.onAllow = {
            asking.remove(key)
            allow()
        }
        request.onDecline = {
            asking.remove(key)
            decline()
        }
        present(request)
    }

    static func isAsking(_ key: String) -> Bool { asking.contains(key) }

    /// The focused chat window, else the screen-level overlay: the overlay floats above other
    /// apps, so it's only for when no Osaurus window is up.
    static func scope(focusedChat: UUID?, chatVisible: (UUID) -> Bool) -> ThemedAlertScope {
        if let focusedChat, chatVisible(focusedChat) { return .chat(focusedChat) }
        return .toastOverlay
    }

    /// Takes `key`'s question down unanswered.
    static func withdraw(_ key: String) {
        asking.remove(key)
        guard let open = shown.removeValue(forKey: key) else { return }
        ThemedAlertCenter.shared.dismiss(scope: open.scope, id: open.id)
    }

    private static func show(_ request: Request) {
        let id = UUID()
        // The focused chat window, else the overlay above other apps: the person may be anywhere on this Mac.
        let scope = Self.scope(
            focusedChat: ChatWindowManager.shared.lastFocusedWindowId,
            chatVisible: { ChatWindowManager.shared.getNSWindow(id: $0)?.isVisible == true }
        )
        let key = request.key
        shown[key] = (scope, id)
        ThemedAlertCenter.shared.present(
            ThemedAlertRequest(
                id: id,
                title: request.title,
                message: request.message,
                buttons: [
                    .cancel(request.cancelTitle) { request.onDecline() },
                    .destructive(request.allowTitle) { request.onAllow() },
                ],
                onDismiss: {
                    if shown[key]?.id == id {
                        shown[key] = nil
                        asking.remove(key)
                    }
                    ThemedAlertCenter.shared.dismiss(scope: scope, id: id)
                }
            ),
            scope: scope
        )
    }

    #if DEBUG
        static func _resetForTesting() {
            asking = []
            shown = [:]
            present = { show($0) }
        }
    #endif
}
