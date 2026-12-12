//
//  ChatConfigurationStore.swift
//  osaurus
//
//  Persistence for ChatConfiguration (Application Support bundle directory)
//  Now delegates to AppConfiguration for cached reads.
//

import Foundation

@MainActor
public enum ChatConfigurationStore {
    /// Optional directory override for tests
    public static var overrideDirectory: URL?

    /// Load chat configuration from cache (no file I/O)
    /// File I/O is handled by AppConfiguration singleton
    public static func load() -> ChatConfiguration {
        let config = AppConfiguration.shared.chatConfig
        FileChangeJournal.setSharedEnabled(config.fileHistoryRetention.enabled)
        return config
    }

    /// Save chat configuration to disk and update cache
    public static func save(_ configuration: ChatConfiguration) {
        FileChangeJournal.setSharedEnabled(configuration.fileHistoryRetention.enabled)
        AppConfiguration.shared.updateChatConfig(configuration)
    }
}
