//
//  ModelUnloadCause.swift
//  osaurus
//
//  Why a local model last left memory, in the user's terms. Kept apart from
//  `ModelRuntimeResidencyChangeReason`, whose exact values drive chat-chip
//  recovery: an idle timer shortened by a window close and a GC sweep after
//  a window close are both "window closed" here, not idle or model switch.
//

import Foundation

enum ModelUnloadCause: String, Sendable, Equatable {
    case idle
    case windowClosed
    case memoryPressure
    case anotherModel
    case manual
    case settings
    case quit

    init(_ reason: ModelRuntimeResidencyChangeReason, releasedByChatClose: Bool) {
        switch reason {
        case .idlePolicy: self = releasedByChatClose ? .windowClosed : .idle
        case .memoryPressure: self = .memoryPressure
        case .modelSwitch, .handoff: self = .anotherModel
        case .settingsClear: self = .settings
        case .shutdown: self = .quit
        case .explicit, .initial, .load: self = .manual
        }
    }

    /// The reply row's label while this model loads again. Nil where the
    /// user caused the unload or it needs no explanation; the row then reads
    /// "Loading model…".
    var reloadLabel: String? {
        switch self {
        case .idle: L("Reloading model. It was unloaded after being idle.")
        case .memoryPressure: L("Reloading model. It was unloaded because your Mac was low on memory.")
        case .anotherModel: L("Reloading model. Another model needed the room.")
        case .windowClosed, .manual, .settings, .quit: nil
        }
    }
}
