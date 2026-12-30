//
//  FoldModelChoice.swift
//  osaurus
//
//  Whether the conversation's model may write folds. When the chosen model's
//  provider isn't connected, the picker puts another model in its place, often
//  Apple's small on-device one. Folds wait then: they stay for good, and that
//  model's window would set a much smaller budget.
//

import Foundation

struct FoldModelChoice: Equatable {
    static let foundation = "foundation"

    /// The model picked by hand since the chat was opened.
    var picked: String?
    /// The Orchestrator's own model.
    var preferred: String?
    /// The model the chat was last saved with, which may be a stand-in.
    var saved: String?

    /// `isServed`: a connected provider or this Mac can run the model now.
    func mayFold(with model: String, isOnDevice: Bool, isServed: (String) -> Bool) -> Bool {
        guard isServed(model) else { return false }
        if model == picked || model == preferred { return true }
        guard model != Self.foundation else { return false }
        if picked == nil, preferred == nil, saved == nil { return true }
        guard model == saved else { return false }
        return !isOnDevice || preferred.map(isServed) ?? true
    }
}
