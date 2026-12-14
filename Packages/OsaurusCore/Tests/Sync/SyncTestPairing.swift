//
//  SyncTestPairing.swift
//  OsaurusCoreTests
//
//  Pairs two cores as the users do on both screens: on version 1 both
//  confirm the number; on version 2 the new device types the host's code and
//  the host approves it.
//

import Foundation
import OsaurusSync

enum SyncTestPairing {
    /// Confirms on `host` and `joiner` once each is waiting for its user. Call
    /// after `joiner.pairWithOffer`; `confirmPairing` throws until the number is up.
    /// Version 1 hosts only: a version 2 host approves instead (`pair`).
    static func confirm(host: SyncCore, joiner: SyncCore, timeout: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var hostDone = false
        var joinerDone = false
        while !(hostDone && joinerDone) {
            if !hostDone { hostDone = (try? host.confirmPairing(device: joiner.deviceKey())) != nil }
            if !joinerDone { joinerDone = (try? joiner.confirmPairing(device: host.deviceKey())) != nil }
            guard Date() < deadline else {
                throw CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: "pairing number never came up"])
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Adds `joiner` to `host`'s account the way the account pairs: the QR route and the number
    /// on version 1; on version 2 the typed code, approved on `host` as `role` (nil: the default).
    /// The cores must already know each other's addresses.
    static func pair(_ joiner: SyncCore, into host: SyncCore, role: DeviceRole? = nil, timeout: TimeInterval = 30)
        async throws
    {
        let offer = try host.pairingOffer(ttlMs: 120_000)
        if try host.accountVersion() >= 2, let code = offer.typedCode {
            try await approveTypedCode(host: host, joiner: joiner, code: code, role: role, timeout: timeout)
        } else {
            try await joiner.pairWithOffer(payload: offer.payload)
            try await confirm(host: host, joiner: joiner, timeout: timeout)
        }
    }

    /// Version 2's typed-code route: `joiner` types `code`, and `host` approves once it's asked.
    static func approveTypedCode(
        host: SyncCore, joiner: SyncCore, code: String, role: DeviceRole? = nil, timeout: TimeInterval = 30
    ) async throws {
        let joinerKey = joiner.deviceKey()
        let hostKey = host.deviceKey()
        let joining = Task { try await joiner.pairWithHost(device: hostKey, code: code) }
        let deadline = Date().addingTimeInterval(timeout)
        while (try? host.approvePairing(device: joinerKey, digits: nil, role: role)) == nil {
            guard Date() < deadline else {
                joining.cancel()
                throw CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: "the host was never asked to approve"])
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await joining.value
    }
}
