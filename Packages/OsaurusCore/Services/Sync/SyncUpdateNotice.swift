//
//  SyncUpdateNotice.swift
//  osaurus
//
//  Words for devices whose version of Osaurus doesn't fully sync with this
//  one's (`CoreEvent.incompatiblePeer`): the user's own, or somebody's they
//  share a chat with. Which of the two is older isn't known, and nothing is
//  lost. `SyncStatusModel.openNeedsUpdate` is the other case, chats that a
//  newer version saved.
//

import Foundation

enum SyncUpdateNotice {
    /// The devices by name; those of other people have none here yet, and are said once.
    static func names(_ devices: [String], name: (String) -> String?) -> [String] {
        let known = devices.compactMap(name)
        return known + (known.count < devices.count ? [L("someone you share a chat with")] : [])
    }

    static func message(_ names: [String]) -> String {
        String(
            format: L("This Mac and %@ have different versions of Osaurus. Some messages won't arrive until all of them have the latest one. Nothing is lost: what is waiting is sent then."),
            names.formatted(.list(type: .and)))
    }

    /// After a recovery: until they update, they don't take in which devices are out. Nil with nobody to name.
    static func afterRecovery(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        return String(
            format: L("Ask for an update of Osaurus on %@. Until then, what is written there can still reach the devices you left out."),
            names.formatted(.list(type: .and)))
    }
}
