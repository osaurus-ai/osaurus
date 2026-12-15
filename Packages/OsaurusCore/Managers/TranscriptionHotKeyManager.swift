//
//  TranscriptionHotKeyManager.swift
//  osaurus
//
//  Manages the global hotkey for activating Transcription Mode.
//  Uses a separate signature from the main chat hotkey to avoid conflicts.
//

import AppKit
import Carbon.HIToolbox

/// Manages global hotkey registration for Transcription Mode
@MainActor
public final class TranscriptionHotKeyManager {
    public static let shared = TranscriptionHotKeyManager()

    private let registration = HotKeyManager(signature: 0x4F54_4D53, id: 200)

    private init() {}

    /// Unregister the current hotkey
    public func unregister() {
        registration.unregister()
    }

    /// Register a hotkey with the given handler
    /// - Parameters:
    ///   - hotkey: The hotkey configuration (nil to disable)
    ///   - handler: The closure to call when hotkey is pressed
    @discardableResult
    public func register(hotkey: Hotkey?, handler: @escaping () -> Void) -> Bool {
        registration.register(hotkey: hotkey, handler: handler)
    }
}
