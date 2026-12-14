//
//  PhonePairing.swift
//  osaurus
//
//  Adding a device to this Mac's sync account: what the QR code encodes
//  (`PhonePairingLink.qrText`), and the flow every surface that shows the
//  code shares (the Devices page and the last onboarding step).
//

import Combine
import Foundation
import OsaurusSync

enum PhonePairingLink {
    /// `osaurus.ai`'s apple-app-site-association hands `/pair` to the iPhone app
    /// (docs/SYNC_MOBILE_CONTRACT.md §1). The offer rides in the fragment, which
    /// a browser never sends to the server.
    static let base = URL(string: "https://osaurus.ai/pair")!
    /// The iPhone and iPad app. TestFlight until the App Store release.
    static let appURL = URL(string: "https://testflight.apple.com/join/yTF86bVb")!

    private static let hosts: Set<String> = ["osaurus.ai", "www.osaurus.ai"]

    /// What the QR code shows for `payload`. A version 1 offer (`osaurus-pair:2:`) stays raw: iPhone builds
    /// before iOSaurus #23 (TestFlight 1.0 (17)) read only text that starts with `osaurus-pair:` and ignore the
    /// link. A version 2 offer (`osaurus-pair:3:`) is the link, which the Camera opens in the app: every
    /// iPhone build that can join a version 2 account reads it.
    static func qrText(for payload: String) -> String {
        guard let version = offerVersion(payload), version >= accountVersion2Offer else { return payload }
        return url(for: payload).absoluteString
    }

    /// The `osaurus-pair:<version>:` of a version 2 account's offer.
    static let accountVersion2Offer = 3

    /// The version field of an `osaurus-pair:<version>:…` offer, or nil.
    static func offerVersion(_ payload: String) -> Int? {
        let prefix = SyncStatusModel.pairingPayloadPrefix
        let text = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(prefix) else { return nil }
        let field = text.dropFirst(prefix.count).prefix { $0 != ":" }
        guard !field.isEmpty, field.count <= 4, field.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(field)
    }

    /// The https link for `payload`; the payload rides in the fragment.
    static func url(for payload: String) -> URL {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.percentEncodedFragment = payload.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
        return components.url ?? base
    }

    /// The `osaurus-pair:` payload in `text`: the payload itself, or a pairing
    /// link that carries it. Nil for anything else.
    static func payload(from text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(SyncStatusModel.pairingPayloadPrefix) { return text }
        guard let components = URLComponents(string: text),
            components.scheme?.lowercased() == "https",
            let host = components.host?.lowercased(), hosts.contains(host),
            components.path == base.path || components.path == base.path + "/",
            let fragment = components.fragment?.trimmingCharacters(in: .whitespacesAndNewlines),
            fragment.hasPrefix(SyncStatusModel.pairingPayloadPrefix)
        else { return nil }
        return fragment
    }
}

/// One showing of the pairing code: the owner check, a fresh code that
/// renews itself while it is on screen, the number both devices show, and
/// what is left over when the surface goes away. Reads its state from
/// `SyncStatusModel`, which runs the pairing.
@MainActor
final class PhonePairingFlow: ObservableObject {
    enum Phase: Equatable {
        /// Nothing asked for yet: one click shows a code.
        case ready
        /// Sync is opening, or the code is being made.
        case preparing
        case showingCode(PairingOffer)
        /// Both devices show `confirmation.code`; the person answers here.
        case checkNumber(SyncStatusModel.PairingConfirmation)
        case paired(deviceName: String)
        case failed(String)
        /// Sync can't open on this Mac.
        case unavailable(String)
        /// Touch ID or the password was cancelled, so no code is shown.
        case needsOwner
    }

    let model: SyncStatusModel
    /// Showing a code, or about to.
    @Published private(set) var isActive = false
    @Published private(set) var ownerDeclined = false
    private var startsWhenOpen = false
    private var cancellables: Set<AnyCancellable> = []

    init(model: SyncStatusModel = .shared) {
        self.model = model
        model.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        model.$pairing
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pairing in
                MainActor.assumeIsolated { self?.pairingChanged(pairing) }
            }
            .store(in: &cancellables)
        model.$isOpen
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isOpen in
                MainActor.assumeIsolated { if isOpen { self?.startIfWaiting() } }
            }
            .store(in: &cancellables)
    }

    var phase: Phase {
        Self.phase(
            pairing: model.pairing,
            isOpen: model.isOpen,
            openError: model.openError,
            ownerDeclined: ownerDeclined,
            isActive: isActive
        )
    }

    static func phase(
        pairing: SyncStatusModel.Pairing,
        isOpen: Bool,
        openError: String?,
        ownerDeclined: Bool,
        isActive: Bool
    ) -> Phase {
        if !isOpen, let openError { return .unavailable(openError) }
        if ownerDeclined { return .needsOwner }
        switch pairing {
        case let .offering(offer): return .showingCode(offer)
        case let .confirming(confirmation): return .checkNumber(confirmation)
        case let .paired(name): return .paired(deviceName: name)
        case let .failed(message): return .failed(message)
        case .idle, .expired, .joining: return isActive ? .preparing : .ready
        }
    }

    /// Asks for the owner, then shows a code once sync is open. Showing a
    /// code adds whoever scans it, so it never appears without the owner.
    /// `onConfirmed` runs once the owner has said yes (a surface that shows the code only then).
    func begin(onConfirmed: (() -> Void)? = nil) {
        guard !isActive, model.pairing != .joining else { return }
        isActive = true
        ownerDeclined = false
        model.start()
        model.dismissPairingResult()
        Task { @MainActor in
            guard await CredentialReveal.confirmOwner(reason: L("show a code that adds a device to your sync account"))
            else {
                guard isActive else { return }
                isActive = false
                ownerDeclined = true
                return
            }
            guard isActive else { return }
            startsWhenOpen = true
            onConfirmed?()
            startIfWaiting()
        }
    }

    /// Another code after a pairing ended, added or not. The owner already
    /// confirmed for this showing.
    func again() {
        guard isActive else { return begin() }
        model.dismissPairingResult()
        startsWhenOpen = true
        startIfWaiting()
    }

    /// The surface went away: a code still showing stops working, and a number
    /// not yet answered is turned down. A finished pairing's result is cleared.
    func end() {
        isActive = false
        startsWhenOpen = false
        ownerDeclined = false
        switch model.pairing {
        case .offering: model.cancelPairing()
        case .confirming: model.rejectPairing()
        // A join this Mac sent carries on.
        case .joining: return
        case .idle, .paired, .failed, .expired: break
        }
        model.dismissPairingResult()
    }

    private func startIfWaiting() {
        guard startsWhenOpen, isActive, model.isOpen else { return }
        startsWhenOpen = false
        model.startPairing()
    }

    /// The code ran out with the surface still up: a new one in its place.
    private func pairingChanged(_ pairing: SyncStatusModel.Pairing) {
        guard isActive, pairing == .expired else { return }
        model.startPairing()
    }
}
