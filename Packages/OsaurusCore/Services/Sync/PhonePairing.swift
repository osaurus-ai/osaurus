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
    /// link. A version 2 offer (`osaurus-pair:4:`) is the link, which the Camera opens in the app: every
    /// iPhone build that can join a version 2 account reads it. The link carries `hints`.
    static func qrText(for payload: String, hints: AddressHints = AddressHints()) -> String {
        guard let version = offerVersion(payload), version >= accountVersion2Offer else { return payload }
        return url(for: payload, hints: hints).absoluteString
    }

    // MARK: Address hints

    /// Where the device that shows the code listens, so the one that scans it dials it at once
    /// instead of waiting on mDNS (which macOS can block, and an iPhone can't send) or the discovery
    /// server. In the link's query (`a=<ip:port>`, `r=<relay url>`); the core still checks the device
    /// key when it connects, so a wrong hint only fails the dial. Readers that predate them ignore
    /// the query.
    struct AddressHints: Equatable, Sendable {
        /// `ip:port`, at most `maxAddresses`.
        var addresses: [String] = []
        var relay: String?

        var isEmpty: Bool { addresses.isEmpty && relay == nil }
    }

    static let addressQueryName = "a"
    static let relayQueryName = "r"
    /// Keeps the QR code small enough to scan from the screen.
    static let maxAddresses = 2

    /// The hints in the core's `localAddress()` (`<device>;<ip:port>…;relay=<url>…`): its IPv4
    /// addresses on `lanAddresses` (this Mac's Wi-Fi and Ethernet, not VPN, bridge or link-local
    /// ones), and its first relay.
    static func hints(fromLocalAddress address: String?, lanAddresses: Set<String>) -> AddressHints {
        guard let address else { return AddressHints() }
        var hints = AddressHints()
        for part in address.split(separator: ";").dropFirst() {
            if let relay = part.wholeMatch(of: /relay=(.+)/)?.1 {
                if hints.relay == nil { hints.relay = String(relay) }
                continue
            }
            guard hints.addresses.count < maxAddresses,
                let colon = part.lastIndex(of: ":"),
                lanAddresses.contains(String(part[..<colon])),
                !hints.addresses.contains(String(part))
            else { continue }
            hints.addresses.append(String(part))
        }
        return hints
    }

    /// This Mac's hints now: the running core's addresses on Wi-Fi and Ethernet, and its relay.
    @MainActor
    static func currentHints() -> AddressHints {
        hints(fromLocalAddress: SyncService.shared.core?.localAddress(), lanAddresses: lanIPv4Addresses())
    }

    /// The IPv4 addresses of this Mac's `en` interfaces that are up, without link-local ones.
    static func lanIPv4Addresses() -> Set<String> {
        var result: Set<String> = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard let sockaddr = entry.pointee.ifa_addr, sockaddr.pointee.sa_family == UInt8(AF_INET),
                flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                String(cString: entry.pointee.ifa_name).hasPrefix("en")
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sockaddr, socklen_t(sockaddr.pointee.sa_len), &host, socklen_t(host.count), nil, 0,
                NI_NUMERICHOST) == 0
            else { continue }
            let ip = String(cString: host)
            if !ip.hasPrefix("169.254.") { result.insert(ip) }
        }
        return result
    }

    /// The hints a pairing link carries. Empty for raw payloads and links without them; anything
    /// that isn't an IP address and port, or an https relay URL, is dropped.
    static func hints(from text: String) -> AddressHints {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.hasPrefix(SyncStatusModel.pairingPayloadPrefix), let components = URLComponents(string: text)
        else { return AddressHints() }
        var hints = AddressHints()
        for item in components.queryItems ?? [] {
            guard let value = item.value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { continue }
            switch item.name {
            case addressQueryName where hints.addresses.count < maxAddresses && isSocketAddress(value):
                hints.addresses.append(value)
            case relayQueryName where hints.relay == nil:
                if let url = URL(string: value), url.scheme?.lowercased() == "https", url.host != nil {
                    hints.relay = value
                }
            default:
                break
            }
        }
        return hints
    }

    /// `hints` for the core's `addPeerAddress`, naming the device in `payload`. Nil without hints or a device.
    static func peerAddress(payload: String, hints: AddressHints) -> String? {
        guard !hints.isEmpty else { return nil }
        let fields = payload.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count >= 4, fields[2].allSatisfy(\.isHexDigit), !fields[2].isEmpty else { return nil }
        return ([String(fields[2])] + hints.addresses + (hints.relay.map { ["relay=\($0)"] } ?? []))
            .joined(separator: ";")
    }

    /// An IPv4 `a.b.c.d:port`, or an IPv6 `[addr]:port`.
    private static func isSocketAddress(_ value: String) -> Bool {
        guard let colon = value.lastIndex(of: ":"), let port = UInt16(value[value.index(after: colon)...]), port > 0
        else { return false }
        var host = String(value[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
            var address = in6_addr()
            return inet_pton(AF_INET6, host, &address) == 1
        }
        var address = in_addr()
        return inet_pton(AF_INET, host, &address) == 1
    }

    /// The `osaurus-pair:<version>:` of a version 2 account's offer. The core refuses 3, from builds before
    /// the account log.
    static let accountVersion2Offer = 4

    /// The version field of an `osaurus-pair:<version>:…` offer, or nil.
    static func offerVersion(_ payload: String) -> Int? {
        let prefix = SyncStatusModel.pairingPayloadPrefix
        let text = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(prefix) else { return nil }
        let field = text.dropFirst(prefix.count).prefix { $0 != ":" }
        guard !field.isEmpty, field.count <= 4, field.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(field)
    }

    /// The https link for `payload`; the payload rides in the fragment, `hints` in the query.
    static func url(for payload: String, hints: AddressHints = AddressHints()) -> URL {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        let items =
            hints.addresses.prefix(maxAddresses).map { URLQueryItem(name: addressQueryName, value: $0) }
            + (hints.relay.map { [URLQueryItem(name: relayQueryName, value: $0)] } ?? [])
        if !items.isEmpty { components.queryItems = items }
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
