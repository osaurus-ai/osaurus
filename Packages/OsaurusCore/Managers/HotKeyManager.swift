//
//  HotKeyManager.swift
//  osaurus
//
//  Created by Terence on 10/26/25.
//

import AppKit
import Carbon.HIToolbox

@MainActor
final class HotKeyManager {
    static let shared = HotKeyManager(signature: 0x4F53_5553, id: 100)

    private let identifier: EventHotKeyID
    private var registered: Hotkey?
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var action: (() -> Void)?

    init(signature: OSType, id: UInt32) {
        identifier = EventHotKeyID(signature: signature, id: id)
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        action = nil
        registered = nil
    }

    // MARK: - Generic registration using Chat Hotkey model
    /// Acquire the new binding before releasing the working one. A failed
    /// change must not silently disable the previous shortcut.
    @discardableResult
    func register(hotkey: Hotkey?, handler: @escaping () -> Void) -> Bool {
        guard let hotkey else {
            unregister()
            return true
        }
        if hotkey.matches(registered) {
            action = handler
            return true
        }

        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            hotkey.keyCode,
            hotkey.carbonModifiers,
            identifier,
            GetEventDispatcherTarget(),
            UInt32(0),
            &ref
        )
        guard status == noErr, let ref else { return registrationFailed(hotkey) }
        if eventHandlerRef == nil, !installHandler() {
            UnregisterEventHotKey(ref)
            return registrationFailed(hotkey)
        }
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = ref
        registered = hotkey
        action = handler
        return true
    }

    private func registrationFailed(_ hotkey: Hotkey) -> Bool {
        ToastManager.shared.error(L("Shortcut unavailable"), message: hotkey.displayString)
        return false
    }

    private func installHandler() -> Bool {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(UInt32(kEventClassKeyboard)),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let handlerUPP: EventHandlerUPP = { _, event, userData in
            guard let event else { return noErr }
            var hkID = EventHotKeyID()
            let size = MemoryLayout.size(ofValue: hkID)
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                size,
                nil,
                &hkID
            )
            guard err == noErr, let userData else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            return MainActor.assumeIsolated {
                guard hkID.signature == manager.identifier.signature, hkID.id == manager.identifier.id
                else { return OSStatus(eventNotHandledErr) }
                manager.action?()
                return noErr
            }
        }
        var refHandler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetEventDispatcherTarget(),
            handlerUPP,
            1,
            &eventSpec,
            selfPtr,
            &refHandler
        )
        guard installStatus == noErr else { return false }
        eventHandlerRef = refHandler
        return true
    }
}
