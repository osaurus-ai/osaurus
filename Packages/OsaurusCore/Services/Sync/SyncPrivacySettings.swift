//
//  SyncPrivacySettings.swift
//  osaurus
//
//  The Privacy Filter page's four rows from the iPhone (`privacy_settings`): the filter, Skip Code
//  Blocks, Encrypt Chats With Attested Models (in the manage state's `privacy`), and Forget
//  Redactions in Every Conversation. Each goes through the same store the Mac's page writes.
//

import Foundation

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

    /// `setPrivacy`: changes only the switches it names, on the configuration as it is now, so a change made on
    /// the Mac meanwhile stays. Nil when it names none.
    static func apply(
        enabled: Bool?,
        skipCodeBlocks: Bool?,
        encryptedChat: Bool?
    ) -> SyncDeviceFeedContract.PrivacySettings? {
        guard enabled != nil || skipCodeBlocks != nil || encryptedChat != nil else { return nil }
        if enabled != nil || skipCodeBlocks != nil {
            var config = PrivacyFilterStore.snapshot()
            if let enabled { config.enabled = enabled }
            if let skipCodeBlocks { config.skipCodeBlocks = skipCodeBlocks }
            PrivacyFilterStore.save(config)
        }
        if let encryptedChat { OsaurusRouter.setEncryptedChatEnabled(encryptedChat) }
        return current()
    }

    /// `forgetRedactions`: as the page's Forget button.
    static func forgetRedactions() async {
        await SessionRedactionStore.shared.invalidateAll()
    }
}
