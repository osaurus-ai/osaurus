//
//  SyncDeviceKeys.swift
//  osaurus
//
//  The device keys this Mac had in accounts it left. Chats name the Mac that
//  runs or served them by its key, and leaving an account gives this Mac
//  another one: without this, its own chats would look like another Mac's.
//

import Foundation
import OsaurusSync

enum SyncDeviceKeys {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current = ""
    nonisolated(unsafe) private static var former: Set<String> = []

    /// Reads them as the core opens: leaving an account closes it and opens it again.
    static func read(_ core: SyncCore) {
        let left = Set(((try? core.leftAccounts()) ?? []).map(\.device))
        let me = core.deviceKey()
        lock.withLock {
            current = me
            former = left.subtracting([me])
        }
    }

    /// `device` as this Mac is named now, if it's a key it had before.
    static func resolve(_ device: String?) -> String? {
        guard let device else { return nil }
        return lock.withLock { former.contains(device) ? current : device }
    }

    /// Names this Mac by its present key on the chats that moved into its account, so that it runs them again and
    /// the user's other devices list them under it. The copies kept from the old account stay as they are.
    /// Reads the core: call off the main thread, inside `SyncConversationStore.performWrite`.
    static func adoptMovedChats(core: SyncCore) {
        let keys = [SyncConversationMapper.TagKey.hostDevice, SyncConversationMapper.TagKey.servedBy]
        for device in lock.withLock({ former }) {
            for key in keys {
                let filter = ConversationFilter(tags: [Tag(key: key, value: device)])
                for chat in (try? core.conversationsFiltered(filter: filter)) ?? []
                where !chat.fromLeftAccount && !chat.readOnly {
                    let tags = chat.tags.map { tag in
                        keys.contains(tag.key) ? Tag(key: tag.key, value: resolve(tag.value) ?? tag.value) : tag
                    }
                    try? core.setConversationTags(scope: chat.scope, tags: tags)
                }
            }
        }
    }
}
