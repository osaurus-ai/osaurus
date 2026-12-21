//
//  TrexRegistration.swift
//  osaurus
//
//  Registers TREX's text/VLM backend and zero-GPU bundle inspector into
//  `LocalRuntimeBackends` at launch when `TrexLM` is linked.
//  Auxiliary domain slots (embedding, image/video, decision, privacy NER) are
//  owned separately by `TrexAuxiliaryRegistration`.
//

import Foundation

enum TrexRegistration {
    /// Registers `TrexTextBackend.shared` and `TrexBundleInspector.shared` when
    /// `TrexLM` is linked into this build. Safe to call repeatedly (idempotent).
    static func register() {
        #if canImport(TrexLM)
            LocalRuntimeBackends.registerTrexText(TrexTextBackend.shared)
            LocalRuntimeBackends.registerTrexBundleInspector(TrexBundleInspector.shared)
        #endif
    }
}

/// Public entry point for host apps and headless CLIs (`osaurus-evals`) to
/// register all compiled local runtime backends before resolving engines.
public enum LocalRuntimeBootstrap {
    /// Registers TREX text/VLM, bundle inspection, and auxiliary domain
    /// backends when `TrexLM` is linked into this build. Safe to call
    /// repeatedly (idempotent).
    public static func registerBackends() {
        TrexRegistration.register()
        TrexAuxiliaryRegistration.registerIfAvailable()
    }
}
