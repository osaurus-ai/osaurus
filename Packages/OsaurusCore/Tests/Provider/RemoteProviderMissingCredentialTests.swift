//
//  RemoteProviderMissingCredentialTests.swift
//  osaurusTests
//
//  An API-key provider must never look connected while its requests go out
//  without a usable credential. OpenRouter serves `/models` without auth, so
//  a model list alone used to "connect" a provider whose chats then failed
//  with HTTP 401 ("Failed to authenticate request with Clerk").
//

import Foundation
import Testing
import os

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct RemoteProviderMissingCredentialTests {

    // MARK: - Key normalization

    @Test func normalizedAPIKeyStripsPasteArtifacts() {
        #expect(RemoteProviderKeychain.normalizedAPIKey("sk-or-v1-abc\n") == "sk-or-v1-abc")
        #expect(RemoteProviderKeychain.normalizedAPIKey("  sk-or-v1-abc\r\n") == "sk-or-v1-abc")
        #expect(RemoteProviderKeychain.normalizedAPIKey("\tsk-or-\u{200B}v1-abc") == "sk-or-v1-abc")
        #expect(RemoteProviderKeychain.normalizedAPIKey("sk-or-v1-abc") == "sk-or-v1-abc")
        #expect(RemoteProviderKeychain.normalizedAPIKey(" \n ").isEmpty)
    }

    // MARK: - Auth header detection

    @Test func sendableAuthHeaderDetection() {
        typealias M = RemoteProviderManager
        #expect(M.hasSendableAPIKeyHeader(["Authorization": "Bearer sk-or-v1-abc"], providerType: .openaiLegacy))
        #expect(M.hasSendableAPIKeyHeader(["authorization": "Bearer sk-or-v1-abc"], providerType: .openaiLegacy))
        #expect(M.hasSendableAPIKeyHeader(["x-api-key": "sk-ant"], providerType: .anthropic))
        #expect(M.hasSendableAPIKeyHeader(["x-goog-api-key": "g"], providerType: .gemini))
        #expect(M.hasSendableAPIKeyHeader(["api-key": "a"], providerType: .azureOpenAI))

        #expect(!M.hasSendableAPIKeyHeader([:], providerType: .openaiLegacy))
        #expect(!M.hasSendableAPIKeyHeader(["HTTP-Referer": "https://osaurus.ai"], providerType: .openaiLegacy))
        #expect(!M.hasSendableAPIKeyHeader(["Authorization": "Bearer sk-or-v1-abc\n"], providerType: .openaiLegacy))
        #expect(!M.hasSendableAPIKeyHeader(["Authorization": "  "], providerType: .openaiLegacy))
        #expect(!M.hasSendableAPIKeyHeader(["api-key": "a"], providerType: .anthropic))
    }

    @Test func missingCredentialErrorsMapKeychainAvailability() {
        typealias M = RemoteProviderManager
        let present = M.apiKeyConnectError(providerName: "OpenRouter", availability: .present)
        let unavailable = M.apiKeyConnectError(providerName: "OpenRouter", availability: .unavailable)
        let absent = M.apiKeyConnectError(providerName: "OpenRouter", availability: .absent)
        let corrupt = M.apiKeyConnectError(providerName: "OpenRouter", availability: .corrupt)

        guard case .unsendableAPIKey = present else { Issue.record("present → \(present)"); return }
        guard case .apiKeyUnavailable = unavailable else { Issue.record("unavailable → \(unavailable)"); return }
        guard case .missingAPIKey = absent else { Issue.record("absent → \(absent)"); return }
        guard case .missingAPIKey = corrupt else { Issue.record("corrupt → \(corrupt)"); return }

        // A locked Keychain recovers on its own; a missing key needs the user.
        #expect(M.isTransientConnectError(unavailable))
        #expect(!unavailable.requiresCredentialFix)
        #expect(!M.isTransientConnectError(absent))
        #expect(absent.requiresCredentialFix)
        #expect(present.requiresCredentialFix)
        #expect(absent.errorDescription?.contains("Settings → Providers") == true)
    }

    // MARK: - Connect

    @Test func connectWithoutSavedKeyFailsBeforeDiscovery() async throws {
        await RemoteProviderTestLock.shared.run {
            let manager = RemoteProviderManager.shared
            let provider = RemoteProvider(
                name: "OpenRouter No Key",
                host: "openrouter.ai",
                basePath: "/api/v1",
                authType: .apiKey,
                providerType: .openaiLegacy
            )
            manager._testInstallConnectedProvider(provider, discoveredModels: [])
            defer {
                manager.testFetchModelsOverride = nil
                manager._testRemoveProviders(ids: [provider.id])
            }
            var discoveryCalled = false
            manager.testFetchModelsOverride = { _ in
                discoveryCalled = true
                return ["openai/gpt-4o"]
            }

            // Test processes never read the login Keychain, so no key is saved.
            await #expect(throws: RemoteProviderError.self) {
                try await manager.connect(providerId: provider.id)
            }

            let state = manager.providerStates[provider.id]
            #expect(!discoveryCalled)
            #expect(state?.isConnected == false)
            #expect(state?.requiresAuth == true)
            #expect(state?.lastFailureWasTransient == false)
            #expect(state?.lastError?.contains("No API key is saved for OpenRouter No Key") == true)
            #expect(manager.service(for: provider.id) == nil)
        }
    }

    @Test func connectRejectsOpenRouterKeyThatFailsKeyProbe() async throws {
        await RemoteProviderTestLock.shared.run {
            let manager = RemoteProviderManager.shared
            let provider = RemoteProvider(
                name: "OpenRouter Bad Key",
                host: "openrouter.ai",
                basePath: "/api/v1",
                customHeaders: ["Authorization": "Bearer sk-or-v1-revoked"],
                authType: .apiKey,
                providerType: .openaiLegacy
            )
            manager._testInstallConnectedProvider(provider, discoveredModels: [])
            defer {
                manager.testFetchModelsOverride = nil
                manager.testConnectionTransportOverride = nil
                manager._testRemoveProviders(ids: [provider.id])
            }
            manager.testFetchModelsOverride = { _ in ["openai/gpt-4o"] }
            var probed: URLRequest?
            manager.testConnectionTransportOverride = { request in
                probed = request
                return Self.response(request, status: 401, body: #"{"error":{"message":"User not found.","code":401}}"#)
            }

            await #expect(throws: RemoteProviderError.self) {
                try await manager.connect(providerId: provider.id)
            }

            #expect(probed?.url?.absoluteString == "https://openrouter.ai/api/v1/key")
            #expect(probed?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-v1-revoked")
            let state = manager.providerStates[provider.id]
            #expect(state?.isConnected == false)
            #expect(state?.requiresAuth == true)
            #expect(state?.lastError?.contains("Authentication failed for OpenRouter Bad Key") == true)
            #expect(state?.lastError?.contains("User not found.") == true)
            #expect(manager.service(for: provider.id) == nil)
        }
    }

    @Test func connectAcceptsOpenRouterKeyThatPassesKeyProbe() async throws {
        await RemoteProviderTestLock.shared.run {
            let manager = RemoteProviderManager.shared
            let provider = RemoteProvider(
                name: "OpenRouter Good Key",
                host: "openrouter.ai",
                basePath: "/api/v1",
                customHeaders: ["Authorization": "Bearer sk-or-v1-good"],
                authType: .apiKey,
                providerType: .openaiLegacy
            )
            manager._testInstallConnectedProvider(provider, discoveredModels: [])
            defer {
                manager.testFetchModelsOverride = nil
                manager.testConnectionTransportOverride = nil
                manager._testRemoveProviders(ids: [provider.id])
            }
            manager.testFetchModelsOverride = { _ in ["openai/gpt-4o"] }
            manager.testConnectionTransportOverride = { request in
                Self.response(request, status: 200, body: #"{"data":{"label":"sk-or-v1-goo...","usage":0}}"#)
            }

            try? await manager.connect(providerId: provider.id)

            let state = manager.providerStates[provider.id]
            #expect(state?.isConnected == true)
            #expect(state?.requiresAuth == false)
            #expect(state?.discoveredModels == ["openai/gpt-4o"])
        }
    }

    @Test func testConnectionSendsNormalizedKeyAndSurfacesOpenRouterKeyRejection() async throws {
        await RemoteProviderTestLock.shared.run {
            let manager = RemoteProviderManager.shared
            defer { manager.testConnectionTransportOverride = nil }
            var requests: [URLRequest] = []
            manager.testConnectionTransportOverride = { request in
                requests.append(request)
                if request.url?.path == "/api/v1/models" {
                    return Self.response(request, status: 200, body: #"{"data":[{"id":"openai/gpt-4o"}]}"#)
                }
                return Self.response(request, status: 401, body: #"{"error":{"message":"User not found.","code":401}}"#)
            }

            do {
                _ = try await manager.testConnection(
                    host: "openrouter.ai",
                    providerProtocol: .https,
                    port: nil,
                    basePath: "/api/v1",
                    authType: .apiKey,
                    providerType: .openaiLegacy,
                    apiKey: "sk-or-v1-pasted\n",
                    headers: [:]
                )
                Issue.record("Expected the /key probe to reject the key")
            } catch RemoteProviderError.authenticationFailed(let name, let detail) {
                #expect(name == "OpenRouter")
                #expect(detail.contains("User not found."))
            } catch {
                Issue.record("Unexpected error: \(error)")
            }

            #expect(requests.map { $0.url?.path } == ["/api/v1/models", "/api/v1/key"])
            #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-v1-pasted" })
        }
    }

    // MARK: - Chat 401

    @Test func chat401OnAPIKeyProviderSetsDurableCheckKeyState() async throws {
        await RemoteProviderTestLock.shared.run {
            let manager = RemoteProviderManager.shared
            let provider = RemoteProvider(
                name: "key-wire",
                host: "key-wire.test",
                providerProtocol: .https,
                port: nil,
                basePath: "/api/v1",
                authType: .apiKey,
                providerType: .openaiLegacy
            )
            manager._testInstallConnectedProvider(provider, discoveredModels: ["fixture"])
            defer { manager._testRemoveProviders(ids: [provider.id]) }

            KeyWireURLProtocol.state.withLock {
                $0 = .init(status: 401, body: #"{"error":{"message":"Failed to authenticate request with Clerk","code":401}}"#)
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [KeyWireURLProtocol.self]
            let service = RemoteProviderService(
                provider: provider, models: ["fixture"], resolvedHeaders: ["Authorization": "Bearer sk-or-v1-x"],
                urlSession: URLSession(configuration: configuration))

            var message = ""
            do {
                let stream = try await ChatExecutionContext.$voiceCallPrivacy.withValue(.off) {
                    try await service.streamWithTools(
                        messages: [.init(role: "user", content: "hi")],
                        parameters: .init(temperature: nil, maxTokens: 16), stopSequences: [], tools: [],
                        toolChoice: nil, requestedModel: "key-wire/fixture")
                }
                for try await _ in stream {}
                Issue.record("Expected HTTP 401")
            } catch {
                message = error.localizedDescription
            }
            await service.invalidateSession()

            #expect(message.contains("HTTP 401: Authentication failed for key-wire"))
            #expect(message.contains("Failed to authenticate request with Clerk"))

            for _ in 0..<50 where manager.providerStates[provider.id]?.requiresAuth != true {
                await Task.yield()
            }
            let state = manager.providerStates[provider.id]
            #expect(state?.requiresAuth == true)
            #expect(state?.isConnected == false)
            #expect(state?.lastError?.contains("Check or re-enter the API key") == true)
        }
    }

    @Test func chat401OnNonAPIKeyProviderLeavesStateAlone() async throws {
        await RemoteProviderTestLock.shared.run {
            let manager = RemoteProviderManager.shared
            let provider = RemoteProvider(
                name: "no-auth-wire", host: "127.0.0.1", basePath: "/v1", authType: .none,
                providerType: .openaiLegacy)
            let service = manager._testInstallConnectedProvider(
                provider, discoveredModels: ["fixture"], installService: true)
            defer { manager._testRemoveProviders(ids: [provider.id]) }

            let text = service?.chatHTTPErrorMessage(statusCode: 401, detail: "nope")
            for _ in 0..<10 { await Task.yield() }

            #expect(text == "HTTP 401: nope")
            #expect(manager.providerStates[provider.id]?.requiresAuth == false)
            #expect(manager.providerStates[provider.id]?.isConnected == true)
        }
    }

    // MARK: - Helpers

    private static func response(_ request: URLRequest, status: Int, body: String) -> (Data, URLResponse) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!
        return (Data(body.utf8), response)
    }
}

private final class KeyWireURLProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var status = 200
        var body = ""
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "key-wire.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, body) = Self.state.withLock { ($0.status, $0.body) }
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])
        else { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
