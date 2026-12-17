//
//  RemoteProviderKeychain.swift
//  osaurus
//
//  Secure Keychain storage for remote OpenAI-compatible provider credentials.
//

import Foundation

public struct RemoteProviderOAuthTokens: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var accountId: String

    public init(accessToken: String, refreshToken: String, expiresAt: Date, accountId: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.accountId = accountId
    }

    public var isExpired: Bool {
        expiresAt <= Date().addingTimeInterval(60)
    }
}

/// Keychain wrapper for secure remote provider credential storage
public enum RemoteProviderKeychain {
    private static var service: String {
        KeychainQueryHelpers.usesConnectedDesignProviders
            ? KeychainQueryHelpers.designProviderService : "ai.osaurus.remote"
    }

    static var isStorageDisabled: Bool { KeychainQueryHelpers.disablesKeychain(for: service) }

    public static func runOffCooperativeExecutor<T: Sendable>(
        _ operation: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: operation())
            }
        }
    }

    // MARK: - API Key Management

    /// Strip surrounding whitespace and every control character from a pasted
    /// key. A key carrying one (a trailing newline from copy-paste is common)
    /// can't be sent as an HTTP header, so `isSafeHeader` would drop the whole
    /// auth header and the provider would answer 401.
    public static func normalizedAPIKey(_ apiKey: String) -> String {
        let scalars = apiKey.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Save an API key for a provider ID
    @discardableResult
    public static func saveAPIKey(_ apiKey: String, for providerId: UUID) -> Bool {
        guard let keyData = normalizedAPIKey(apiKey).data(using: .utf8) else { return false }
        if KeychainQueryHelpers.disablesKeychain(for: service) { return false }
        return setData(keyData, account: apiKeyAccount(for: providerId))
    }

    /// Retrieve an API key for a provider ID. Normalized on read too, so keys
    /// saved before normalization existed still produce a sendable header.
    public static func getAPIKey(for providerId: UUID) -> String? {
        if KeychainQueryHelpers.disablesKeychain(for: service) { return nil }
        return getData(account: apiKeyAccount(for: providerId))
            .flatMap { String(data: $0, encoding: .utf8) }
            .map(normalizedAPIKey)
    }

    /// Delete an API key for a provider ID
    @discardableResult
    public static func deleteAPIKey(for providerId: UUID) -> Bool {
        if KeychainQueryHelpers.disablesKeychain(for: service) { return true }
        return deleteItem(account: apiKeyAccount(for: providerId))
    }

    /// Check if an API key exists for a provider ID
    public static func hasAPIKey(for providerId: UUID) -> Bool {
        return getAPIKey(for: providerId) != nil
    }

    /// Typed availability of the API key, distinguishing a definitively
    /// missing key from a keychain that can't answer right now.
    public static func apiKeyAvailability(for providerId: UUID) -> SecretAvailability {
        if KeychainQueryHelpers.disablesKeychain(for: service) { return .absent }
        return availability(account: apiKeyAccount(for: providerId)) {
            String(data: $0, encoding: .utf8) != nil
        }
    }

    // MARK: - OAuth Token Management

    @discardableResult
    public static func saveOAuthTokens(_ tokens: RemoteProviderOAuthTokens, for providerId: UUID) -> Bool {
        guard let tokenData = try? JSONEncoder().encode(tokens) else { return false }
        if KeychainQueryHelpers.disablesKeychain(for: service) { return false }
        return setData(tokenData, account: oauthAccount(for: providerId))
    }

    @discardableResult
    public static func saveOAuthTokensOffMainActor(_ tokens: RemoteProviderOAuthTokens, for providerId: UUID) async
        -> Bool
    {
        await runOffCooperativeExecutor {
            saveOAuthTokens(tokens, for: providerId)
        }
    }

    public static func getOAuthTokens(for providerId: UUID) -> RemoteProviderOAuthTokens? {
        if KeychainQueryHelpers.disablesKeychain(for: service) { return nil }
        guard let data = getData(account: oauthAccount(for: providerId)) else { return nil }
        do {
            return try JSONDecoder().decode(RemoteProviderOAuthTokens.self, from: data)
        } catch {
            // Corrupt stored blob, not absence: surface via availability and
            // logs so the caller can offer a re-sign-in instead of silently
            // treating the account as signed out.
            NSLog("RemoteProviderKeychain: stored OAuth token blob failed to decode")
            return nil
        }
    }

    /// Typed availability of the OAuth token blob, distinguishing corrupt
    /// stored data and a transiently unavailable keychain from absence.
    public static func oauthTokensAvailability(for providerId: UUID) -> SecretAvailability {
        if KeychainQueryHelpers.disablesKeychain(for: service) { return .absent }
        return availability(account: oauthAccount(for: providerId)) {
            (try? JSONDecoder().decode(RemoteProviderOAuthTokens.self, from: $0)) != nil
        }
    }

    @discardableResult
    public static func deleteOAuthTokens(for providerId: UUID) -> Bool {
        if KeychainQueryHelpers.disablesKeychain(for: service) { return true }
        return deleteItem(account: oauthAccount(for: providerId))
    }

    public static func hasOAuthTokens(for providerId: UUID) -> Bool {
        getOAuthTokens(for: providerId) != nil
    }

    // MARK: - Session OAuth tokens
    //
    // A nil session is the primary one, in the account above. Other
    // sessions keep theirs in `<providerUUID>.session.<sessionUUID>.oauth.tokens`.

    @discardableResult
    public static func saveOAuthTokens(_ tokens: RemoteProviderOAuthTokens, for providerId: UUID, session: UUID?)
        -> Bool
    {
        guard let session else { return saveOAuthTokens(tokens, for: providerId) }
        guard let data = try? JSONEncoder().encode(tokens) else { return false }
        return SessionKeychainItems.write(
            service: service, account: SessionKeychainItems.account(providerId, session: session, suffix: "oauth.tokens"),
            data: data)
    }

    public static func getOAuthTokens(for providerId: UUID, session: UUID?) -> RemoteProviderOAuthTokens? {
        guard let session else { return getOAuthTokens(for: providerId) }
        let account = SessionKeychainItems.account(providerId, session: session, suffix: "oauth.tokens")
        return SessionKeychainItems.read(service: service, account: account)
            .flatMap { try? JSONDecoder().decode(RemoteProviderOAuthTokens.self, from: $0) }
    }

    public static func oauthTokensAvailability(for providerId: UUID, session: UUID?) -> SecretAvailability {
        guard let session else { return oauthTokensAvailability(for: providerId) }
        return SessionKeychainItems.availability(
            service: service, account: SessionKeychainItems.account(providerId, session: session, suffix: "oauth.tokens")
        ) { (try? JSONDecoder().decode(RemoteProviderOAuthTokens.self, from: $0)) != nil }
    }

    @discardableResult
    public static func deleteOAuthTokens(for providerId: UUID, session: UUID?) -> Bool {
        guard let session else { return deleteOAuthTokens(for: providerId) }
        return SessionKeychainItems.delete(
            service: service, account: SessionKeychainItems.account(providerId, session: session, suffix: "oauth.tokens"))
    }

    // MARK: - Header Secret Management

    /// Save a secret header value for a provider
    @discardableResult
    public static func saveHeaderSecret(_ value: String, key: String, for providerId: UUID) -> Bool {
        guard let valueData = value.data(using: .utf8) else { return false }
        if KeychainQueryHelpers.disablesKeychain(for: service) { return false }
        return setData(valueData, account: headerAccount(key: key, for: providerId))
    }

    /// Retrieve a secret header value for a provider
    public static func getHeaderSecret(key: String, for providerId: UUID) -> String? {
        if KeychainQueryHelpers.disablesKeychain(for: service) { return nil }
        return getData(account: headerAccount(key: key, for: providerId)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Delete a secret header value for a provider
    @discardableResult
    public static func deleteHeaderSecret(key: String, for providerId: UUID) -> Bool {
        if KeychainQueryHelpers.disablesKeychain(for: service) { return true }
        return deleteItem(account: headerAccount(key: key, for: providerId))
    }

    /// Delete all secrets for a provider (API key + all header secrets)
    public static func deleteAllSecrets(for providerId: UUID) {
        if KeychainQueryHelpers.disablesKeychain(for: service) { return }
        deleteAPIKey(for: providerId)
        deleteOAuthTokens(for: providerId)

        // Sweep any remaining `<uuid>.*` accounts (header secrets).
        let accountPrefix = "\(providerId.uuidString)."
        for account in allAccounts() where account.hasPrefix(accountPrefix) {
            deleteItem(account: account)
        }
    }

    // MARK: - Account naming

    private static func apiKeyAccount(for providerId: UUID) -> String {
        "\(providerId.uuidString).apiKey"
    }

    private static func oauthAccount(for providerId: UUID) -> String {
        "\(providerId.uuidString).oauth.tokens"
    }

    private static func headerAccount(key: String, for providerId: UUID) -> String {
        "\(providerId.uuidString).header.\(key)"
    }

    // MARK: - Generic CRUD
    //
    // All items route through the shared `Keychain` helper.

    /// Map the typed read outcome for `account` into a `SecretAvailability`,
    /// using `decodes` to detect a corrupt payload.
    private static func availability(
        account: String, decodes: (Data) -> Bool
    ) -> SecretAvailability {
        switch Keychain.readItem(service: service, account: account) {
        case .found(let data):
            return decodes(data) ? .present : .corrupt
        case .notFound, .disabled:
            return .absent
        case .unavailable, .accessDenied, .failure:
            return .unavailable
        }
    }

    @discardableResult
    private static func setData(_ data: Data, account: String) -> Bool {
        Keychain.write(service: service, account: account, data: data)
    }

    private static func getData(account: String) -> Data? {
        Keychain.read(service: service, account: account)
    }

    @discardableResult
    private static func deleteItem(account: String) -> Bool {
        Keychain.delete(service: service, account: account)
    }

    private static func allAccounts() -> [String] {
        Keychain.allAccounts(service: service)
    }
}
