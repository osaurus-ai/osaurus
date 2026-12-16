//
//  SyncAddDevice.swift
//  osaurus
//
//  Add a Device on a version 2 account, on the Mac already in it: the offer
//  (a QR code and a typed code), the approval (name, role, and on the QR route
//  the digits the new device shows), then waiting for the new device. A value
//  that core events and `approvePairing` results move along, so every screen
//  and error in the client guide's "Pairing into a version 2 account" is
//  testable without a window. `SyncStatusModel` owns the one in use.
//

import Foundation
import OsaurusSync

struct SyncAddDevice: Equatable {
    /// One offer allows this many exchanges, whatever their outcome.
    static let attemptsPerOffer = 5
    /// The offer's lifetime: the core's two-minute maximum.
    static let offerTTLMs: UInt64 = 120_000

    enum Screen: Equatable {
        /// The core is making the offer.
        case preparing
        /// The QR code and the typed code. `notice` says why the last attempt ended.
        case offer(Offer)
        case approval(Approval)
        /// Approved here; the new device's user may still be joining. `offer` is what a failed
        /// attempt goes back to.
        case waiting(name: String, offer: Offer)
        case paired(name: String)
        /// The offer closed. `canRetry` offers a new code.
        case closed(message: String, canRetry: Bool)
    }

    struct Offer: Equatable {
        let offer: PairingOffer
        let expiresAt: Date
        var attemptsUsed = 0
        var notice: String?

        var attemptsLeft: Int { max(0, SyncAddDevice.attemptsPerOffer - attemptsUsed) }
    }

    struct Approval: Equatable {
        let device: String
        let name: String
        let platform: Platform
        /// The platform's default, capped at what the device already has.
        let defaultRole: DeviceRole
        var role: DeviceRole
        /// Route A: the user types the six digits the new device shows.
        let enterDigits: Bool
        var digits = ""
        var notice: String?
        /// The offer to go back to when this attempt ends.
        var offer: Offer
    }

    private(set) var screen: Screen = .preparing

    /// The offer is still up: cancelling the window has to close it.
    var isOfferOpen: Bool {
        switch screen {
        case .preparing, .offer, .approval, .waiting: true
        case .paired, .closed: false
        }
    }

    // MARK: - Offer

    mutating func offerReady(_ offer: PairingOffer, now: Date = Date()) {
        screen = .offer(Offer(offer: offer, expiresAt: now.addingTimeInterval(Double(Self.offerTTLMs) / 1000)))
    }

    mutating func offerFailed(_ error: Error) {
        let message: String
        if let error = error as? SyncError, error.code == SyncErrorCode.permissionDenied {
            message = L("Only an admin device can add devices. Add it from a Mac or PC that's an admin.")
        } else {
            message = error.syncUserMessage
        }
        screen = .closed(message: message, canRetry: true)
    }

    /// The countdown ran out before the core said the offer closed.
    mutating func offerTimedOut(now: Date = Date()) {
        guard case let .offer(offer) = screen, now >= offer.expiresAt else { return }
        screen = .closed(message: L("The code expired."), canRetry: true)
    }

    // MARK: - Events

    mutating func apply(_ event: CoreEvent, deviceName: (String) -> String?) {
        switch event {
        case let .pairingApproval(device, name, platform, role, enterDigits):
            let offer: Offer
            switch screen {
            case let .offer(open): offer = open
            case let .approval(previous): offer = previous.offer
            default: return
            }
            var next = offer
            next.notice = nil
            screen = .approval(
                Approval(
                    device: device, name: name, platform: platform, defaultRole: role, role: role,
                    enterDigits: enterDigits, offer: next))
        case let .pairingFailed(reason):
            attemptEnded(reason)
        case let .pairingOfferClosed(reason):
            offerClosed(reason)
        case let .paired(device):
            var waited: String?
            if case let .waiting(name, _) = screen { waited = name }
            screen = .paired(name: deviceName(device) ?? waited ?? L("your other device"))
        default:
            break
        }
    }

    /// An attempt ended on this device. Each one used an attempt; the offer stays open while
    /// attempts remain, and `pairingOfferClosed` follows when it doesn't.
    private mutating func attemptEnded(_ reason: String) {
        var offer: Offer
        switch screen {
        case let .offer(open): offer = open
        case let .approval(approval): offer = approval.offer
        case let .waiting(_, open): offer = open
        default: return
        }
        if Self.closesOffer(reason) {
            screen = .closed(message: Self.message(for: reason), canRetry: Self.offersNewCode(reason))
            return
        }
        offer.attemptsUsed += 1
        offer.notice = Self.noticeWithAttempts(Self.message(for: reason), left: offer.attemptsLeft)
        screen = .offer(offer)
    }

    private mutating func offerClosed(_ reason: String) {
        if reason == "a device was paired" { return }
        if case .paired = screen { return }
        screen = .closed(message: Self.message(for: reason), canRetry: true)
    }

    // MARK: - The approval

    mutating func setRole(_ role: DeviceRole) {
        guard case var .approval(approval) = screen else { return }
        approval.role = role
        approval.notice = nil
        screen = .approval(approval)
    }

    mutating func setDigits(_ digits: String) {
        guard case var .approval(approval) = screen else { return }
        approval.digits = String(digits.filter(Self.isPairingDigit).prefix(6))
        approval.notice = nil
        screen = .approval(approval)
    }

    /// `approvePairing` returned: wait for the new device.
    mutating func approved() {
        guard case let .approval(approval) = screen else { return }
        screen = .waiting(name: approval.name, offer: approval.offer)
    }

    /// `approvePairing` threw.
    mutating func approveFailed(_ error: Error) {
        guard case var .approval(approval) = screen else { return }
        let code = (error as? SyncError)?.code
        switch code {
        case SyncErrorCode.invalidInput? where Self.canApprove(approval):
            // Nothing wrong with the field: the core already has the first approval, and its role stands.
            screen = .waiting(name: approval.name, offer: approval.offer)
        case SyncErrorCode.invalidInput?:
            approval.notice = String(format: L("Type the six digits shown on %@."), approval.name)
            screen = .approval(approval)
        case SyncErrorCode.permissionDenied?:
            approval.role = approval.defaultRole
            approval.notice = String(
                format: L("%@ is already a Member of your account. Pairing again keeps its role; change it after it's added."),
                approval.name)
            screen = .approval(approval)
        case SyncErrorCode.pairing?:
            screen = .closed(message: L("That device stopped pairing. Show a new code to try again."), canRetry: true)
        default:
            approval.notice = error.syncUserMessage
            screen = .approval(approval)
        }
    }

    /// The user declined here: `rejectPairing` closes the whole offer.
    mutating func declined() {
        guard case .approval = screen else { return }
        screen = .closed(message: L("Pairing was declined."), canRetry: true)
    }

    // MARK: - Copy

    /// The digits, grouped "123 456".
    static func grouped(_ code: String) -> String {
        SyncStatusModel.groupedConfirmationCode(code)
    }

    static func canApprove(_ approval: Approval) -> Bool {
        !approval.enterDigits || approval.digits.count == 6
    }

    /// The first digit of each script the core reads as ASCII digits (its `ascii_digit`): ASCII,
    /// Arabic-Indic, Persian, NKo, the Indic scripts, Thai, Lao, Tibetan, Myanmar, Khmer, Mongolian
    /// and fullwidth. The field keeps them as typed; the core compares them as their ASCII ones.
    private static let digitZeros: [UInt32] = [
        0x30, 0x0660, 0x06F0, 0x07C0, 0x0966, 0x09E6, 0x0A66, 0x0AE6, 0x0B66, 0x0BE6, 0x0C66, 0x0CE6, 0x0D66,
        0x0DE6, 0x0E50, 0x0ED0, 0x0F20, 0x1040, 0x17E0, 0x1810, 0xFF10,
    ]

    static func isPairingDigit(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let value = character.unicodeScalars.first?.value else { return false }
        return digitZeros.contains { ($0..<$0 + 10).contains(value) }
    }

    /// The offer is gone after these: start again with a new code, or (declined) by choice.
    private static func closesOffer(_ reason: String) -> Bool {
        [
            "the pairing code expired",
            "the pairing code expired before pairing finished",
            "pairing was declined on the other device",
            "pairing was cancelled on the other device",
        ].contains(reason)
    }

    private static func offersNewCode(_ reason: String) -> Bool {
        reason.hasPrefix("the pairing code expired")
    }

    private static func noticeWithAttempts(_ message: String, left: Int) -> String {
        switch left {
        case 0: return message
        case 1: return message + " " + L("1 attempt left on this code.")
        default: return message + " " + String(format: L("%lld attempts left on this code."), left)
        }
    }

    /// The client guide's copy for each stable reason; any other reason as it is.
    static func message(for reason: String) -> String {
        switch reason {
        case "the digits typed don't match the new device's":
            return L("The digits didn't match. Scan the code again on the new device.")
        case "the pairing code didn't match":
            return L("Wrong code. The new device can type it again.")
        case "pairing with a typed code works only on the same local network":
            return L("Typed codes work only on the same network, not over a VPN. Scan the QR code instead.")
        case "another device is being paired":
            return L("Another device is pairing. Try again in a moment.")
        case "invalid or expired code":
            return L("That code has expired or been used up. Ask for a new one.")
        case "too many pairing attempts":
            return L("Too many attempts.")
        case "the pairing code expired", "the pairing code expired before pairing finished":
            return L("The code expired.")
        case "pairing was declined", "pairing was declined on the new device":
            return L("Pairing was declined.")
        case "pairing was declined on the other device":
            return L("Pairing was declined on the other device.")
        case "pairing was cancelled on the other device":
            return L("Pairing was cancelled on the other device.")
        case "new device disconnected":
            return L("The new device disconnected before pairing finished.")
        default:
            return reason
        }
    }
}
