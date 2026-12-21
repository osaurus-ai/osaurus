//
//  TrexAuxiliaryRegistration.swift
//  osaurus
//
//  Populates `LocalRuntimeBackends` with the four TREX auxiliary domain
//  backends (embeddings, System One decisions, privacy NER, and image/video
//  diffusion) when `TrexLM` is vendored and linked. Compiles to a clean no-op
//  on vMLX-only builds.
//

import Foundation

public enum TrexAuxiliaryRegistration {
    /// Registers `TrexEmbeddingBackend.shared`, `TrexDecisionBackend.shared`,
    /// `TrexPrivacyNERBackend.shared`, and `TrexImageVideoBackend.shared` into
    /// `LocalRuntimeBackends` when `TrexLM` is linked.
    public static func registerIfAvailable() {
        #if canImport(TrexLM)
            LocalRuntimeBackends.registerTrexEmbedding(TrexEmbeddingBackend.shared)
            LocalRuntimeBackends.registerTrexDecision(TrexDecisionBackend.shared)
            LocalRuntimeBackends.registerTrexPrivacyNER(TrexPrivacyNERBackend.shared)
            LocalRuntimeBackends.registerTrexImageVideo(TrexImageVideoBackend.shared)
        #endif
    }

    /// Clears the four auxiliary TREX backend registrations (used by tests to
    /// isolate state).
    static func unregisterAll() {
        LocalRuntimeBackends.registerTrexEmbedding(nil)
        LocalRuntimeBackends.registerTrexDecision(nil)
        LocalRuntimeBackends.registerTrexPrivacyNER(nil)
        LocalRuntimeBackends.registerTrexImageVideo(nil)
    }
}
