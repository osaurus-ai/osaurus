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
