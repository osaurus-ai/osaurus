import Foundation
import os

/// Thread-safe cache of per-model capabilities discovered from Ollama's
/// `POST /api/show` endpoint (`capabilities: ["completion", "tools", "thinking", "vision"]`)
/// for both the Ollama preset (`localhost:11434/v1`) and custom OpenAI-compatible
/// providers pointing at an Ollama server (e.g. `127.0.0.1:11434/v1`).
enum OllamaModelCatalog {
    private static let box = OSAllocatedUnfairLock<[UUID: [String: Set<String>]]>(initialState: [:])

    static func replace(providerId: UUID, capabilitiesByModel: [String: Set<String>]) {
        let normalized = Dictionary(
            capabilitiesByModel.map { ($0.key.lowercased(), Set($0.value.map { $0.lowercased() })) },
            uniquingKeysWith: { first, _ in first }
        )
        box.withLock { $0[providerId] = normalized }
    }

    static func remove(providerId: UUID) {
        box.withLock { _ = $0.removeValue(forKey: providerId) }
    }

    static func removeAll() {
        box.withLock { $0 = [:] }
    }

    static func capabilities(providerId: UUID, modelId: String) -> Set<String>? {
        let key = modelId.lowercased()
        return box.withLock { $0[providerId]?[key] }
    }

    /// Resolve discovered Ollama `/api/show` capabilities for either a picker-prefixed
    /// remote model ID (`"ollama/qwen3.5:4b"`) or a subagent UUID-backed model ID
    /// (`"remote-provider:<uuid>/qwen4:35b-a3b-nvfp4"`).
    static func capabilities(forPrefixedModelId modelID: String, providers: [RemoteProvider]) -> Set<String>? {
        if let spawn = SpawnRemoteModelIdentity.parse(modelID) {
            return capabilities(providerId: spawn.providerId, modelId: spawn.modelId)
        }
        guard let slash = modelID.firstIndex(of: "/") else { return nil }
        let prefix = modelID[..<slash].lowercased()
        let rawModel = String(modelID[modelID.index(after: slash)...]).lowercased()
        guard !rawModel.isEmpty else { return nil }
        for provider in providers
        where RemoteProviderManager.pickerPrefix(for: provider.name) == prefix
            || providerSlug(provider.name) == prefix
            || provider.name.lowercased() == prefix
        {
            if let caps = box.withLock({ $0[provider.id]?[rawModel] }) {
                return caps
            }
        }
        return nil
    }

    static func providerSlug(_ name: String) -> String {
        let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var prevDash = false
        for ch in lowered {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    /// Derive the Ollama root URL (stripping trailing `/v1`) when `provider`
    /// points at an Ollama instance.
    static func ollamaRootURL(for provider: RemoteProvider) -> URL? {
        guard RemoteReasoningPolicy.isOllamaProvider(provider),
            let base = provider.baseURL,
            var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { return nil }
        var path = components.path
        while path.hasSuffix("/") && path.count > 1 { path.removeLast() }
        if path.lowercased().hasSuffix("/v1") {
            path = String(path.dropLast(3))
        }
        components.path = path.isEmpty ? "" : path
        return components.url
    }

    private struct ShowResponse: Decodable {
        let capabilities: [String]?
    }

    /// Best-effort bounded-concurrency probe of `POST <root>/api/show` for
    /// discovered Ollama models. Never throws or fails model discovery if
    /// `/api/show` is blocked by a reverse proxy or unsupported.
    static func fetchAndStoreCapabilities(
        for provider: RemoteProvider,
        models: [String],
        session: URLSession? = nil
    ) async {
        guard !models.isEmpty, let root = ollamaRootURL(for: provider),
            let showURL = URL(
                string: root.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/show")
        else { return }

        let headers = await provider.resolvedHeadersOffMainActor()
        let urlSession = session ?? GlobalProxySettings.sharedSession()
        let batchSize = 8
        var collected: [String: Set<String>] = [:]

        for start in stride(from: 0, to: models.count, by: batchSize) {
            let slice = models[start ..< min(start + batchSize, models.count)]
            await withTaskGroup(of: (String, Set<String>?).self) { group in
                for model in slice {
                    group.addTask {
                        var req = URLRequest(url: showURL)
                        req.httpMethod = "POST"
                        req.timeoutInterval = min(max(provider.timeout, 1.5), 3.0)
                        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
                        guard let body = try? JSONSerialization.data(withJSONObject: ["model": model]) else {
                            return (model, nil)
                        }
                        req.httpBody = body
                        guard let (data, resp) = try? await urlSession.data(for: req),
                            let http = resp as? HTTPURLResponse,
                            (200 ..< 300).contains(http.statusCode),
                            let decoded = try? JSONDecoder().decode(ShowResponse.self, from: data),
                            let caps = decoded.capabilities
                        else {
                            return (model, nil)
                        }
                        return (model, Set(caps.map { $0.lowercased() }))
                    }
                }
                for await (model, caps) in group {
                    if let caps {
                        collected[model.lowercased()] = caps
                    }
                }
            }
        }

        if !collected.isEmpty {
            replace(providerId: provider.id, capabilitiesByModel: collected)
        }
    }
}
