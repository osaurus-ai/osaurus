//
//  MCPOAuthService.swift
//  osaurus
//
//  Sign-in / refresh orchestration for remote MCP providers.
//
//  This is the single entrypoint the UI and `MCPProviderManager` use:
//
//    let result = try await MCPOAuthService.signIn(provider:, hint:)
//      // result includes refreshed MCPOAuthConfig + MCPOAuthTokens
//      // (already saved to Keychain by this service)
//
//    let refreshed = try await MCPOAuthService.refresh(provider:, tokens:)
//      // returns refreshed tokens; saves to Keychain
//
//  All steps follow the MCP `2025-11-25` authorization spec:
//    - PRM (RFC 9728) → ASM (RFC 8414, with OIDC fallback)
//    - `client_id` from an issuer-bound cache, a Client ID Metadata Document,
//      or DCR (RFC 7591), with a fallback path for confidential-client vendors
//      (e.g. HubSpot's MCP Auth Apps) that publish neither and instead require
//      the user to register an OAuth app by hand and supply both `client_id`
//      and `client_secret`. See `MCPOAuthClientMetadata`.
//    - PKCE S256 + state for the authorize step, and RFC 9207 `iss` checks
//      on the authorization response.
//    - RFC 8707 `resource=` parameter on every authorize / token request.
//    - Loopback `http://127.0.0.1:<port>/callback` redirect URI. The port is
//      kernel-assigned by default; vendors that require an exact-match
//      registered redirect URI can pin it via
//      `MCPOAuthConfig.loopbackPort`.
//

import AppKit
import Foundation

public enum MCPOAuthError: LocalizedError, Sendable {
    case invalidServerURL
    case missingClientId
    case missingTokenEndpoint
    case missingAuthorizationEndpoint
    case missingRefreshToken
    case canonicalResourceFailed
    case invalidTokenResponse
    case tokenRequestFailed(Int, String?)
    /// The token endpoint answered with an OAuth error in the body, which
    /// Slack and GitHub do with HTTP 200.
    case tokenError(error: String, description: String?)
    case discovery(MCPOAuthDiscoveryError)
    case registration(MCPOAuthRegistrationError)
    case loopback(OAuthLoopbackError)
    case pkce
    case browserOpenFailed
    case issuerMismatch(expected: String, received: String?)
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .invalidServerURL: return "MCP server URL is not a valid HTTP(S) URL"
        case .missingClientId:
            return
                "OAuth client_id is missing — register an app with the authorization server or paste a client_id manually"
        case .missingTokenEndpoint: return "Authorization server metadata is missing token_endpoint"
        case .missingAuthorizationEndpoint:
            return "Authorization server metadata is missing authorization_endpoint"
        case .missingRefreshToken:
            return "No refresh_token available — the user must sign in again"
        case .canonicalResourceFailed:
            return "Could not derive canonical resource URL for OAuth resource indicator"
        case .invalidTokenResponse: return "OAuth token response was not valid JSON"
        case .tokenRequestFailed(let code, let body):
            if let body, !body.isEmpty {
                return "OAuth token request failed with HTTP \(code): \(body)"
            }
            return "OAuth token request failed with HTTP \(code)"
        case .tokenError(let error, let description):
            if let description, !description.isEmpty {
                return "The service refused the token request: \(error) (\(description))"
            }
            return "The service refused the token request: \(error)"
        case .discovery(let inner): return inner.errorDescription
        case .registration(let inner): return inner.errorDescription
        case .loopback(let inner): return inner.errorDescription
        case .pkce: return "Could not create a secure login challenge"
        case .browserOpenFailed: return "Could not open the browser to complete sign-in"
        case .issuerMismatch(let expected, let received):
            if let received {
                return "Sign-in response came from \(received), expected \(expected). Sign-in was stopped for safety."
            }
            return "Sign-in response from \(expected) did not identify its issuer. Sign-in was stopped for safety."
        case .transport(let msg): return "OAuth network error: \(msg)"
        }
    }
}

/// Result of a successful sign-in: tokens persisted to Keychain + the cached config to
/// stash on the `MCPProvider` so we don't re-discover or re-register on every refresh.
public struct MCPOAuthSignInResult: Sendable, Equatable {
    public let config: MCPOAuthConfig
    public let tokens: MCPOAuthTokens
}

public enum MCPOAuthService {
    /// Conservative default scopes when neither PRM nor `WWW-Authenticate scope=`
    /// gives a hint. `offline_access` is requested so the AS issues a refresh token.
    public static let defaultScopes: [String] = ["offline_access"]

    /// Maximum time to wait for the browser OAuth callback on the loopback listener.
    public static let signInCallbackTimeout: TimeInterval = 300

    /// Run the full OAuth sign-in flow for `provider`.
    ///
    /// - Parameters:
    ///   - provider: Provider record. Its `oauth.clientId` is reused if already DCR-registered.
    ///   - hint: Optional `WWW-Authenticate` challenge from a 401 response, used to skip
    ///     `.well-known` probing and to pull a `scope=` hint.
    ///   - persist: When true (default), tokens are saved to the Keychain under `provider.id`.
    ///     Tests pass `false` to keep the keychain clean.
    @MainActor
    public static func signIn(
        provider: MCPProvider,
        hint: MCPBearerChallenge? = nil,
        persist: Bool = true
    ) async throws -> MCPOAuthSignInResult {
        guard let serverURL = URL(string: provider.url) else {
            throw MCPOAuthError.invalidServerURL
        }
        guard let canonical = MCPOAuthCanonicalURL.canonicalize(serverURL) else {
            throw MCPOAuthError.canonicalResourceFailed
        }

        // 1. Discovery — PRM then ASM. Skipped when the provider record already
        //    carries a complete manual override (both `authorizationEndpoint` and
        //    `tokenEndpoint`); this lets users wire up MCP servers that don't
        //    implement RFC 9728 PRM (e.g. plugins that ship explicit endpoints
        //    in their `.mcp.json` oauth block).
        let (prm, asm): (MCPProtectedResourceMetadata, MCPAuthorizationServerMetadata)
        if let manualPair = manualMetadata(from: provider.oauth, serverURL: serverURL) {
            (prm, asm) = manualPair
        } else {
            do {
                (prm, asm) = try await MCPOAuthDiscovery.shared.discover(
                    serverURL: serverURL,
                    hint: hint?.resourceMetadataURL
                )
            } catch let error as MCPOAuthDiscoveryError {
                throw MCPOAuthError.discovery(error)
            }
        }

        // 2. Resolve scopes.
        let scopes = resolveScopes(provider: provider, prm: prm, asm: asm, hint: hint)

        // 3. Loopback server on an ephemeral port — or a provider-specified
        // fixed port when the vendor requires an exact-match redirect URI
        // (HubSpot's MCP Auth Apps register a single redirect URI with the
        // exact port baked in).
        let pkce: PKCEPair
        do {
            pkce = try PKCE.makePair()
        } catch {
            throw MCPOAuthError.pkce
        }
        let state = PKCE.makeState()

        let loopbackPort: LoopbackPort = {
            if let pinned = provider.oauth?.loopbackPort, pinned != 0 {
                return .fixed(pinned)
            }
            return .ephemeral
        }()

        let server: OAuthLoopbackServer
        do {
            server = try OAuthLoopbackServer(
                expectedState: state,
                port: loopbackPort,
                callbackPath: "/callback"
            )
            try await server.start()
        } catch let error as OAuthLoopbackError {
            throw MCPOAuthError.loopback(error)
        } catch {
            throw MCPOAuthError.transport(error.localizedDescription)
        }
        defer { server.stop() }

        guard let port = server.boundPort, port != 0 else {
            throw MCPOAuthError.loopback(.bindFailed("listener never reported a port"))
        }
        let redirectURI = "http://127.0.0.1:\(port)/callback"

        // 4. Ensure we have a `client_id` (see `MCPOAuthClientMetadata` for the
        //    order): an issuer-bound cached id (manual entry for vendors without
        //    DCR — HubSpot's MCP Auth Apps — or a previous registration), then a
        //    Client ID Metadata Document, then RFC 7591 DCR.
        let metadataDocumentPublished =
            asm.clientIdMetadataDocumentSupported == true
            ? await MCPOAuthClientMetadata.isDocumentPublished()
            : false
        let clientId: String
        switch MCPOAuthClientMetadata.strategy(
            cachedClientId: provider.oauth?.clientId,
            cachedIssuer: provider.oauth?.issuer,
            asm: asm,
            metadataDocumentPublished: metadataDocumentPublished
        ) {
        case .cached(let cached):
            clientId = cached
        case .metadataDocument(let documentClientId):
            clientId = documentClientId
        case .dynamicRegistration(let registrationEndpoint):
            do {
                let registration = try await MCPOAuthRegistration.register(
                    registrationEndpoint: registrationEndpoint,
                    redirectURI: redirectURI,
                    clientName: MCPOAuthClientMetadata.clientName,
                    scopes: scopes
                )
                clientId = registration.clientId
            } catch let error as MCPOAuthRegistrationError {
                throw MCPOAuthError.registration(error)
            }
        case .unavailable:
            throw MCPOAuthError.registration(
                asm.clientIdMetadataDocumentSupported == true
                    ? .metadataDocumentUnavailable : .missingRegistrationEndpoint
            )
        }

        // Confidential-client `client_secret`, when stored in Keychain. Vendors
        // whose ASM advertises `client_secret_post` (HubSpot) need this in
        // every token POST; public-native clients leave it empty and rely on
        // PKCE alone.
        let clientSecret = resolveClientSecret(for: provider.id)
        let clientSecretBasic =
            clientSecret?.isEmpty == false
            && usesClientSecretBasic(asm.tokenEndpointAuthMethodsSupported)

        // 5. Build the authorization URL and open the browser.
        guard let authorizeURL = URL(string: asm.authorizationEndpoint) else {
            throw MCPOAuthError.missingAuthorizationEndpoint
        }
        let url = authorizationURL(
            authorizationEndpoint: authorizeURL,
            clientId: clientId,
            redirectURI: redirectURI,
            codeChallenge: pkce.challenge,
            state: state,
            scopes: scopes,
            resource: canonical,
            extraParameters: offlineAccessParameters(
                for: authorizeURL,
                grantTypesSupported: asm.grantTypesSupported
            )
        )

        guard await NSWorkspace.shared.openAsync(url) else {
            throw MCPOAuthError.browserOpenFailed
        }

        // 6. Wait for callback (bounded so a closed browser tab can't hang forever).
        let callback: OAuthCallbackResult
        do {
            callback = try await server.waitForCallback(timeout: Self.signInCallbackTimeout)
        } catch let error as OAuthLoopbackError {
            throw MCPOAuthError.loopback(error)
        }

        // RFC 9207: reject a code minted by a different authorization server
        // before redeeming it.
        switch MCPOAuthClientMetadata.validateIssuer(callbackURL: callback.url, asm: asm) {
        case .valid:
            break
        case .missing:
            throw MCPOAuthError.issuerMismatch(expected: asm.issuer, received: nil)
        case .mismatch(let received):
            throw MCPOAuthError.issuerMismatch(expected: asm.issuer, received: received)
        }

        // 7. Exchange code for tokens.
        guard let tokenURL = URL(string: asm.tokenEndpoint) else {
            throw MCPOAuthError.missingTokenEndpoint
        }
        let tokens = try await exchangeAuthorizationCode(
            tokenURL: tokenURL,
            clientId: clientId,
            clientSecret: clientSecret,
            clientSecretBasic: clientSecretBasic,
            code: callback.code,
            verifier: pkce.verifier,
            redirectURI: redirectURI,
            resource: canonical
        )

        // 8. Build the cached config and persist tokens. Preserve the
        // `loopbackPort` from the input so the next refresh / re-sign-in
        // keeps using the same port the vendor expects.
        let config = MCPOAuthConfig(
            clientId: clientId,
            redirectURI: redirectURI,
            scopes: scopes,
            resource: canonical,
            issuer: asm.issuer,
            authorizationEndpoint: asm.authorizationEndpoint,
            tokenEndpoint: asm.tokenEndpoint,
            registrationEndpoint: asm.registrationEndpoint,
            serverMetadataCachedAt: Date(),
            loopbackPort: provider.oauth?.loopbackPort,
            clientSecretBasic: clientSecretBasic ? true : nil
        )
        if persist, !MCPProviderKeychain.saveOAuthTokens(tokens, for: provider.id),
            !KeychainQueryHelpers.disablesKeychainForProcess {
            // The in-memory tokens still serve this session; what failed is
            // relaunch durability. Surface it instead of silently signing the
            // user out on next launch.
            NSLog("MCPOAuthService: failed to persist OAuth tokens to Keychain after sign-in")
        }
        print(
            "[Osaurus] MCPOAuthService: sign-in succeeded for '\(provider.name)' "
                + "(hasRefreshToken=\(tokens.refreshToken?.isEmpty == false), "
                + "expiresIn=\(Int(tokens.expiresAt.timeIntervalSinceNow))s)"
        )
        return MCPOAuthSignInResult(config: config, tokens: tokens)
    }

    /// Refresh OAuth tokens using the cached configuration. Saves the result to Keychain
    /// when `persist` is true. Throws if the provider has no refresh_token.
    ///
    /// Concurrent refresh calls for the same provider are coalesced via
    /// `MCPOAuthRefreshGate` so rotating refresh tokens aren't invalidated
    /// by parallel tool calls.
    public static func refresh(
        provider: MCPProvider,
        tokens: MCPOAuthTokens,
        persist: Bool = true,
        session: UUID? = nil
    ) async throws -> MCPOAuthTokens {
        try await MCPOAuthRefreshGate.shared.refresh(
            provider: provider,
            tokens: tokens,
            persist: persist,
            session: session
        )
    }

    /// Single-flight refresh implementation. Call through `refresh(...)` or the gate.
    static func performRefresh(
        provider: MCPProvider,
        tokens: MCPOAuthTokens,
        persist: Bool,
        session: UUID? = nil
    ) async throws -> MCPOAuthTokens {
        guard let oauth = provider.oauth else {
            throw MCPOAuthError.missingClientId
        }
        guard let clientId = oauth.clientId else {
            throw MCPOAuthError.missingClientId
        }
        guard let tokenEndpoint = oauth.tokenEndpoint, let tokenURL = URL(string: tokenEndpoint) else {
            throw MCPOAuthError.missingTokenEndpoint
        }
        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else {
            throw MCPOAuthError.missingRefreshToken
        }

        var form: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientId,
        ]
        // Confidential-client OAuth (HubSpot) rejects refresh requests
        // without `client_secret`. Public clients never store one, so this
        // branch is a no-op for the DCR path.
        var basicCredentials: (String, String)?
        if let secret = resolveClientSecret(for: provider.id), !secret.isEmpty {
            if oauth.clientSecretBasic == true {
                basicCredentials = (clientId, secret)
            } else {
                form["client_secret"] = secret
            }
        }
        if let resource = oauth.resource, !resource.isEmpty {
            form["resource"] = resource
        }
        // RFC 6749 §6: omit `scope` on `grant_type=refresh_token` so the server
        // renews the exact scopes originally granted. Sending requested
        // `oauth.scopes` fails with `invalid_scope` when the user approved a
        // subset via granular consent (e.g. Google Workspace).

        let raw: ParsedTokenResponse
        do {
            raw = try await postTokenRequest(url: tokenURL, form: form, basicCredentials: basicCredentials)
        } catch {
            let safeDetail = MCPProviderProbeRedactor.safeDiagnosticFragment(error.localizedDescription)
            print(
                "[Osaurus] MCPOAuthService: token refresh failed for '\(provider.name)' "
                    + "(\(tokenURL.host ?? "unknown"), permanent=\(isPermanentAuthFailure(error))): \(safeDetail)"
            )
            throw error
        }
        // Refresh-token rotation: some servers (Notion) return a new RT, some (Google) don't.
        // Fall back to the existing one when omitted or empty.
        let rotatedRefresh = raw.refreshToken.flatMap { $0.isEmpty ? nil : $0 }
        let newRefresh = rotatedRefresh ?? refreshToken
        let refreshed = MCPOAuthTokens(
            accessToken: raw.accessToken,
            refreshToken: newRefresh,
            expiresAt: raw.expiresAt,
            scope: raw.scope ?? tokens.scope
        )
        if persist, !MCPProviderKeychain.saveOAuthTokens(refreshed, for: provider.id, session: session),
            !KeychainQueryHelpers.disablesKeychainForProcess {
            // The refreshed tokens still serve this request; what failed is
            // relaunch durability (and rotated refresh tokens may be lost).
            NSLog("MCPOAuthService: failed to persist refreshed OAuth tokens to Keychain")
        }
        print(
            "[Osaurus] MCPOAuthService: token refresh succeeded for '\(provider.name)' "
                + "(\(tokenURL.host ?? "unknown"), rotatedRefreshToken=\(rotatedRefresh != nil), "
                + "expiresIn=\(Int(refreshed.expiresAt.timeIntervalSinceNow))s)"
        )
        return refreshed
    }

    /// True when a token-endpoint failure means cached credentials are permanently
    /// invalid and the user must sign in again (`invalid_grant`, `invalid_token`).
    public static func isPermanentAuthFailure(_ error: Error) -> Bool {
        if case MCPOAuthError.tokenError(let code, _) = error {
            return code == "invalid_grant" || code == "invalid_token"
        }
        guard case MCPOAuthError.tokenRequestFailed(let code, let body) = error else { return false }
        guard code == 400 || code == 401 else { return false }
        let lowered = body?.lowercased() ?? ""
        return lowered.contains("invalid_grant") || lowered.contains("invalid_token")
    }

    // MARK: - Internal helpers (also used by tests)

    /// Vendor-specific authorization query parameters required so the
    /// authorization server issues a `refresh_token`.
    ///
    /// Standard OIDC servers use the `offline_access` scope, which Google
    /// rejects and Dropbox ignores:
    /// - Google (`accounts.google.com`) defaults Web application clients to
    ///   `access_type=online` (no refresh token at all) and omits
    ///   `refresh_token` on subsequent sign-ins when the user's Google account
    ///   already lists the app unless `prompt=consent` is also sent.
    /// - Dropbox (`www.dropbox.com`) issues short-lived access tokens without a
    ///   refresh token unless `token_access_type=offline` is sent.
    public static func offlineAccessParameters(
        for authorizationEndpoint: URL,
        grantTypesSupported: [String]? = nil
    ) -> [String: String] {
        if let grants = grantTypesSupported, !grants.contains("refresh_token") {
            return [:]
        }
        switch authorizationEndpoint.host?.lowercased() {
        case "accounts.google.com":
            return [
                "access_type": "offline",
                "prompt": "consent",
            ]
        case "www.dropbox.com", "dropbox.com":
            return [
                "token_access_type": "offline",
            ]
        default:
            return [:]
        }
    }

    /// Build the authorize URL with the full required parameter set.
    public static func authorizationURL(
        authorizationEndpoint: URL,
        clientId: String,
        redirectURI: String,
        codeChallenge: String,
        state: String,
        scopes: [String],
        resource: String?,
        extraParameters: [String: String] = [:]
    ) -> URL {
        var components = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = components.queryItems ?? []
        var existingNames = Set(items.map(\.name))

        func appendIfMissing(_ name: String, value: String) {
            guard !existingNames.contains(name) else { return }
            items.append(URLQueryItem(name: name, value: value))
            existingNames.insert(name)
        }

        appendIfMissing("response_type", value: "code")
        appendIfMissing("client_id", value: clientId)
        appendIfMissing("redirect_uri", value: redirectURI)
        appendIfMissing("code_challenge", value: codeChallenge)
        appendIfMissing("code_challenge_method", value: "S256")
        appendIfMissing("state", value: state)
        if !scopes.isEmpty {
            appendIfMissing("scope", value: scopes.joined(separator: " "))
        }
        if let resource, !resource.isEmpty {
            appendIfMissing("resource", value: resource)
        }
        for (name, value) in extraParameters.sorted(by: { $0.key < $1.key }) {
            appendIfMissing(name, value: value)
        }
        components.queryItems = items
        return components.url!
    }

    /// Build synthetic PRM/ASM from a provider's manually-supplied OAuth config.
    /// Returns `nil` unless **both** `authorizationEndpoint` and `tokenEndpoint`
    /// are populated — those are the two pieces discovery cannot work around.
    /// Used to support MCP servers that don't implement RFC 9728 PRM but still
    /// expect a standard authorization-code/PKCE flow.
    static func manualMetadata(
        from oauth: MCPOAuthConfig?,
        serverURL: URL
    ) -> (MCPProtectedResourceMetadata, MCPAuthorizationServerMetadata)? {
        guard let oauth,
            let authEndpoint = oauth.authorizationEndpoint, !authEndpoint.isEmpty,
            let tokenEndpoint = oauth.tokenEndpoint, !tokenEndpoint.isEmpty
        else { return nil }

        let issuer =
            oauth.issuer
            ?? authEndpoint.components(separatedBy: "/").prefix(3)
            .joined(separator: "/")
        let prm = MCPProtectedResourceMetadata(
            resource: serverURL.absoluteString,
            authorizationServers: [issuer],
            scopesSupported: oauth.scopes.isEmpty ? nil : oauth.scopes,
            bearerMethodsSupported: ["header"]
        )
        let asm = MCPAuthorizationServerMetadata(
            issuer: issuer,
            authorizationEndpoint: authEndpoint,
            tokenEndpoint: tokenEndpoint,
            registrationEndpoint: oauth.registrationEndpoint,
            scopesSupported: oauth.scopes.isEmpty ? nil : oauth.scopes,
            codeChallengeMethodsSupported: ["S256"],
            grantTypesSupported: ["authorization_code", "refresh_token"],
            tokenEndpointAuthMethodsSupported: oauth.clientSecretBasic == true ? ["client_secret_basic"] : ["none"]
        )
        return (prm, asm)
    }

    /// Resolve the scope list for the authorize/token request.
    /// Precedence: explicit hint scope > saved provider scopes > PRM `scopes_supported` > default.
    static func resolveScopes(
        provider: MCPProvider,
        prm: MCPProtectedResourceMetadata,
        asm: MCPAuthorizationServerMetadata,
        hint: MCPBearerChallenge?
    ) -> [String] {
        if let hintScope = hint?.scope, !hintScope.isEmpty {
            return hintScope.split(separator: " ").map(String.init)
        }
        if let saved = provider.oauth?.scopes, !saved.isEmpty {
            return saved
        }
        if let supported = prm.scopesSupported, !supported.isEmpty {
            return supported
        }
        if let asmScopes = asm.scopesSupported, !asmScopes.isEmpty {
            return asmScopes
        }
        return defaultScopes
    }

    /// Exchange an authorization code for tokens. Always sends `resource=`.
    /// `clientSecret` is sent when non-nil — required for confidential-client
    /// OAuth providers (e.g. HubSpot) — in the form body, or as HTTP Basic
    /// credentials when `clientSecretBasic` is set (Zoom accepts only that).
    public static func exchangeAuthorizationCode(
        tokenURL: URL,
        clientId: String,
        clientSecret: String? = nil,
        clientSecretBasic: Bool = false,
        code: String,
        verifier: String,
        redirectURI: String,
        resource: String?
    ) async throws -> MCPOAuthTokens {
        var form: [String: String] = [
            "grant_type": "authorization_code",
            "client_id": clientId,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": redirectURI,
        ]
        var basicCredentials: (String, String)?
        if let clientSecret, !clientSecret.isEmpty {
            if clientSecretBasic {
                basicCredentials = (clientId, clientSecret)
            } else {
                form["client_secret"] = clientSecret
            }
        }
        if let resource, !resource.isEmpty {
            form["resource"] = resource
        }
        let parsed = try await postTokenRequest(url: tokenURL, form: form, basicCredentials: basicCredentials)
        return MCPOAuthTokens(
            accessToken: parsed.accessToken,
            refreshToken: parsed.refreshToken,
            expiresAt: parsed.expiresAt,
            scope: parsed.scope
        )
    }

    /// Test seam: replace with a fixture-driven token POST in unit tests.
    nonisolated(unsafe) public static var tokenRequestOverride:
        ((URL, [String: String]) async throws -> ParsedTokenResponse)?

    /// Test seam: replace the Keychain lookup for `client_secret` in unit
    /// tests. Production code should leave this nil so the real Keychain
    /// wrapper is used.
    nonisolated(unsafe) public static var clientSecretAccessorOverride: ((UUID) -> String?)?

    /// Resolve the `client_secret` for `providerId`. Tests stub this via
    /// `clientSecretAccessorOverride`; production reads from Keychain.
    static func resolveClientSecret(for providerId: UUID) -> String? {
        if let override = clientSecretAccessorOverride {
            return override(providerId)
        }
        return MCPProviderKeychain.getOAuthClientSecret(for: providerId)
    }

    public struct ParsedTokenResponse: Sendable, Equatable {
        public let accessToken: String
        public let refreshToken: String?
        /// `expires_in` from now, or one hour when the response had none.
        public let expiresAt: Date
        public let scope: String?
        /// `expires_in` as sent; nil when the token has no stated expiry.
        public var expiresIn: TimeInterval? = nil
    }

    /// True when the token endpoint only accepts `client_secret_basic`.
    /// `client_secret_post` is preferred whenever it is allowed (or unstated).
    static func usesClientSecretBasic(_ methods: [String]?) -> Bool {
        guard let methods else { return false }
        return methods.contains("client_secret_basic") && !methods.contains("client_secret_post")
    }

    /// RFC 6749 §2.3.1: id and secret are form-encoded before Base64.
    static func basicAuthorizationHeader(clientId: String, clientSecret: String) -> String {
        let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
        }
        let pair = encode(clientId) + ":" + encode(clientSecret)
        return "Basic " + Data(pair.utf8).base64EncodedString()
    }

    /// The token endpoint POST: the form (or a JSON object when `json`),
    /// with the client secret as HTTP Basic when `basicCredentials` is set.
    static func tokenURLRequest(
        url: URL, form: [String: String], basicCredentials: (String, String)? = nil, json: Bool = false
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let (clientId, clientSecret) = basicCredentials {
            request.setValue(
                basicAuthorizationHeader(clientId: clientId, clientSecret: clientSecret),
                forHTTPHeaderField: "Authorization"
            )
        }
        if json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: form, options: [.sortedKeys])
        } else {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = OAuthFormEncoding.encode(form).data(using: .utf8)
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        return request
    }

    static func postTokenRequest(
        url: URL,
        form: [String: String],
        basicCredentials: (String, String)? = nil,
        json: Bool = false
    ) async throws -> ParsedTokenResponse {
        if let override = tokenRequestOverride {
            return try await override(url, form)
        }

        let request = tokenURLRequest(url: url, form: form, basicCredentials: basicCredentials, json: json)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await MCPOAuthHTTPTransport.noRedirectSession().data(for: request)
        } catch {
            throw MCPOAuthError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw MCPOAuthError.transport("non-HTTP response")
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw MCPOAuthError.tokenRequestFailed(http.statusCode, String(data: data, encoding: .utf8))
        }
        return try parseTokenResponse(data)
    }

    /// Parse a token endpoint response. Internal so tests can drive it without HTTP.
    static func parseTokenResponse(_ data: Data) throws -> ParsedTokenResponse {
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw MCPOAuthError.invalidTokenResponse
        }
        guard let dict = json as? [String: Any] else {
            throw MCPOAuthError.invalidTokenResponse
        }
        // Slack (`ok: false`) and GitHub report failures inside a 2xx body.
        if let error = dict["error"] as? String, !error.isEmpty {
            throw MCPOAuthError.tokenError(error: error, description: dict["error_description"] as? String)
        }
        if dict["ok"] as? Bool == false {
            throw MCPOAuthError.tokenError(error: "unknown_error", description: nil)
        }
        guard let accessToken = dict["access_token"] as? String, !accessToken.isEmpty else {
            throw MCPOAuthError.invalidTokenResponse
        }
        // `expires_in` is RECOMMENDED but not REQUIRED by RFC 6749. Default to 1h
        // when absent so we still refresh proactively rather than waiting for 401.
        let statedExpiry = dict["expires_in"] as? TimeInterval
        let refreshToken = (dict["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let scope = dict["scope"] as? String
        return ParsedTokenResponse(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Date().addingTimeInterval(statedExpiry ?? 3600),
            scope: scope,
            expiresIn: statedExpiry
        )
    }
}
