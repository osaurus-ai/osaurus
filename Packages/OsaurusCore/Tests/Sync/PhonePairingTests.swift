//
//  PhonePairingTests.swift
//  OsaurusCoreTests
//
//  What the QR code shows, the pairing link, the phases the pairing panel walks
//  through, the Devices rail dot, and the legacy 6-digit gate.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

struct PhonePairingLinkTests {
    private static let payload = "osaurus-pair:2:dev_9f3A-b_c:K7Q2-M4XZ"

    private static let version2Payload = "osaurus-pair:3:dev_9f3A-b_c:K7Q2-M4XZ"

    /// TestFlight 1.0 (17) and older read only text that starts with `osaurus-pair:` (iOSaurus
    /// `SyncService.isPairingOffer`) and ignore anything else the scanner sees.
    private static func olderIPhoneReads(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("osaurus-pair:")
    }

    @Test
    func aVersion1QRCodeIsTheRawOfferEveryIPhoneReads() {
        let text = PhonePairingLink.qrText(for: Self.payload)
        #expect(text == Self.payload)
        #expect(Self.olderIPhoneReads(text))
        #expect(PhonePairingLink.payload(from: text) == Self.payload)
    }

    @Test
    func aVersion2QRCodeIsTheLinkTheCameraOpens() {
        let text = PhonePairingLink.qrText(for: Self.version2Payload)
        #expect(text == "https://osaurus.ai/pair#\(Self.version2Payload)")
        #expect(PhonePairingLink.payload(from: text) == Self.version2Payload)
    }

    @Test
    func anOlderIPhoneIgnoresTheLink() {
        #expect(!Self.olderIPhoneReads(PhonePairingLink.url(for: Self.payload).absoluteString))
    }

    @Test
    func theOfferVersionIsReadFromThePayload() {
        #expect(PhonePairingLink.offerVersion(Self.payload) == 2)
        #expect(PhonePairingLink.offerVersion(" \(Self.version2Payload)\n") == 3)
        #expect(PhonePairingLink.offerVersion("osaurus-pair:12345:d:c") == nil)
        #expect(PhonePairingLink.offerVersion("osaurus-pair:x:d:c") == nil)
        #expect(PhonePairingLink.offerVersion("osaurus-pair::d:c") == nil)
        #expect(PhonePairingLink.offerVersion("https://osaurus.ai/pair#\(Self.payload)") == nil)
        // Not a number to compare: shown raw, as an older iPhone reads it.
        #expect(PhonePairingLink.qrText(for: "osaurus-pair:x:d:c") == "osaurus-pair:x:d:c")
    }

    @Test
    func theLinkCarriesThePayloadInItsFragment() {
        let url = PhonePairingLink.url(for: Self.payload)
        #expect(url.scheme == "https")
        #expect(url.host == "osaurus.ai")
        #expect(url.path == "/pair")
        #expect(url.query == nil)
        #expect(url.fragment == Self.payload)
        #expect(url.absoluteString == "https://osaurus.ai/pair#\(Self.payload)")
    }

    @Test
    func theLinkRoundTrips() {
        let link = PhonePairingLink.url(for: Self.payload).absoluteString
        #expect(PhonePairingLink.payload(from: link) == Self.payload)
    }

    @Test
    func theBarePayloadAndEveryAcceptedLinkFormReadTheSame() {
        for text in [
            Self.payload,
            "  \(Self.payload)\n",
            "https://osaurus.ai/pair#\(Self.payload)",
            "https://osaurus.ai/pair/#\(Self.payload)",
            "https://www.osaurus.ai/pair#\(Self.payload)",
            "HTTPS://OSAURUS.AI/pair#\(Self.payload)",
        ] {
            #expect(PhonePairingLink.payload(from: text) == Self.payload, "\(text)")
        }
    }

    @Test
    func anythingElseIsNotAPairingLink() {
        for text in [
            "",
            "hello",
            "http://osaurus.ai/pair#\(Self.payload)",
            "https://evil.example/pair#\(Self.payload)",
            "https://osaurus.ai.evil.example/pair#\(Self.payload)",
            "https://osaurus.ai/pairing#\(Self.payload)",
            "https://osaurus.ai/pair",
            "https://osaurus.ai/pair#not-a-payload",
            "https://osaurus.ai/pair?\(Self.payload)",
        ] {
            #expect(PhonePairingLink.payload(from: text) == nil, "\(text)")
        }
    }

    @Test
    func theAppLinkIsHTTPS() {
        #expect(PhonePairingLink.appURL.scheme == "https")
    }

    // MARK: - Address hints

    private static let device = String(repeating: "ab", count: 32)
    private static let hexPayload = "osaurus-pair:3:\(device):K7Q2-M4XZ-9P0A"
    private static let relay = "https://edag1kfpk3whvwgcf.use1.relay.iroh-svc.com/"
    private static let hints = PhonePairingLink.AddressHints(
        addresses: ["192.168.1.23:51719", "10.0.0.5:51719"], relay: relay)

    @Test
    func theHintsComeFromTheCoresAddressesOnWiFiAndEthernetOnly() {
        let local =
            "\(Self.device);192.168.64.1:51719;192.168.1.23:51719;[fe80::1]:51720;10.0.0.5:51719;172.16.0.9:51719"
            + ";relay=\(Self.relay);relay=https://other.example/"
        let hints = PhonePairingLink.hints(
            fromLocalAddress: local, lanAddresses: ["192.168.1.23", "10.0.0.5", "172.16.0.9"])
        #expect(hints == Self.hints)
        #expect(PhonePairingLink.hints(fromLocalAddress: nil, lanAddresses: ["192.168.1.23"]).isEmpty)
        #expect(PhonePairingLink.hints(fromLocalAddress: Self.device, lanAddresses: []).isEmpty)
    }

    @Test
    func aVersion2LinkCarriesTheHintsAndStillReadsAsTheOffer() {
        let text = PhonePairingLink.qrText(for: Self.hexPayload, hints: Self.hints)
        #expect(text.hasPrefix("https://osaurus.ai/pair?a=192.168.1.23:51719&a=10.0.0.5:51719&r=https://"))
        #expect(text.hasSuffix("#\(Self.hexPayload)"))
        #expect(PhonePairingLink.payload(from: text) == Self.hexPayload)
        #expect(PhonePairingLink.hints(from: text) == Self.hints)
        // The QR code stays small enough to scan from a 168-point square.
        #expect(text.utf8.count <= 271)
    }

    @Test
    func aVersion1CodeStaysRawWhateverTheHints() {
        #expect(PhonePairingLink.qrText(for: Self.payload, hints: Self.hints) == Self.payload)
        #expect(PhonePairingLink.hints(from: Self.payload).isEmpty)
    }

    @Test
    func hintsBecomeTheCoresPeerAddress() {
        #expect(
            PhonePairingLink.peerAddress(payload: Self.hexPayload, hints: Self.hints)
                == "\(Self.device);192.168.1.23:51719;10.0.0.5:51719;relay=\(Self.relay)")
        #expect(PhonePairingLink.peerAddress(payload: Self.hexPayload, hints: .init()) == nil)
        #expect(PhonePairingLink.peerAddress(payload: "osaurus-pair:3::c", hints: Self.hints) == nil)
        #expect(PhonePairingLink.peerAddress(payload: "nonsense", hints: Self.hints) == nil)
    }

    @Test
    func hintsThatArentAddressesAreDropped() {
        let link =
            "https://osaurus.ai/pair?a=not-an-ip:1&a=192.168.1.23:0&a=192.168.1.23&a=[::1]:9&a=1.2.3.4:5&a=6.7.8.9:10"
            + "&r=http://insecure.example/&r=https://relay.example/#\(Self.hexPayload)"
        let hints = PhonePairingLink.hints(from: link)
        #expect(hints.addresses == ["[::1]:9", "1.2.3.4:5"])
        #expect(hints.relay == "https://relay.example/")
    }
}

@MainActor
struct PhonePairingFlowPhaseTests {
    private static let offer = PairingOffer(payload: "osaurus-pair:2:d:c", code: "c", device: "d")

    private func phase(
        _ pairing: SyncStatusModel.Pairing,
        isOpen: Bool = true,
        openError: String? = nil,
        ownerDeclined: Bool = false,
        isActive: Bool = false
    ) -> PhonePairingFlow.Phase {
        PhonePairingFlow.phase(
            pairing: pairing,
            isOpen: isOpen,
            openError: openError,
            ownerDeclined: ownerDeclined,
            isActive: isActive
        )
    }

    @Test
    func nothingIsAskedForUntilThePersonShowsACode() {
        #expect(phase(.idle) == .ready)
        #expect(phase(.expired) == .ready)
        #expect(phase(.idle, isActive: true) == .preparing)
        #expect(phase(.expired, isActive: true) == .preparing)
    }

    @Test
    func aJoinThisMacSentIsNotShownAsACode() {
        #expect(phase(.joining) == .ready)
        #expect(phase(.joining, isActive: true) == .preparing)
    }

    @Test
    func eachPairingStateHasItsPhase() {
        #expect(phase(.offering(Self.offer)) == .showingCode(Self.offer))
        let confirmation = SyncStatusModel.PairingConfirmation(device: "d", name: "iPhone", code: "42", offer: Self.offer)
        #expect(phase(.confirming(confirmation)) == .checkNumber(confirmation))
        #expect(phase(.paired(deviceName: "iPhone")) == .paired(deviceName: "iPhone"))
        #expect(phase(.failed("nope")) == .failed("nope"))
    }

    @Test
    func aDeclinedOwnerCheckAsksAgain() {
        #expect(phase(.idle, ownerDeclined: true) == .needsOwner)
    }

    @Test
    func syncThatCannotOpenWinsOverEverything() {
        #expect(phase(.offering(Self.offer), isOpen: false, openError: "locked", ownerDeclined: true) == .unavailable("locked"))
        #expect(phase(.idle, isOpen: false) == .ready)
        #expect(phase(.idle, isOpen: true, openError: "stale") == .ready)
    }
}

@MainActor
struct DevicesStatusTests {
    private func status(
        isOpen: Bool = true,
        hasOpenError: Bool = false,
        revoked: Bool = false,
        recoveryAvailable: Bool = false,
        networkEnabled: Bool = true,
        otherDevices: Int = 1,
        connected: Int = 1,
        syncing: Bool = false
    ) -> SyncStatusModel.DevicesStatus {
        SyncStatusModel.devicesStatus(
            isOpen: isOpen,
            hasOpenError: hasOpenError,
            revoked: revoked,
            recoveryAvailable: recoveryAvailable,
            networkEnabled: networkEnabled,
            otherDevices: otherDevices,
            connected: connected,
            syncing: syncing
        )
    }

    @Test
    func problemsComeFirst() {
        #expect(status(isOpen: false, hasOpenError: true) == .attention)
        #expect(status(revoked: true) == .attention)
        #expect(status(recoveryAvailable: true) == .attention)
        #expect(status(isOpen: false) == .starting)
        #expect(status(networkEnabled: false) == .off)
    }

    @Test
    func devicesAndConnections() {
        #expect(status(otherDevices: 0, connected: 0) == .noDevices)
        #expect(status(otherDevices: 2, connected: 0) == .waiting)
        #expect(status(otherDevices: 2, connected: 1) == .upToDate)
        #expect(status(otherDevices: 2, connected: 1, syncing: true) == .syncing)
    }

    @Test
    func theRailDotFollowsTheStatus() {
        #expect(DevicesRailButton.dot(for: .attention, pageVisited: true) == .error)
        #expect(DevicesRailButton.dot(for: .waiting, pageVisited: true) == .warning)
        #expect(DevicesRailButton.dot(for: .syncing, pageVisited: true) == .syncing)
        #expect(DevicesRailButton.dot(for: .upToDate, pageVisited: true) == .success)
        #expect(DevicesRailButton.dot(for: .starting, pageVisited: false) == nil)
        #expect(DevicesRailButton.dot(for: .off, pageVisited: false) == nil)
    }

    @Test
    func theInviteDotGoesOnceThePageIsSeen() {
        #expect(DevicesRailButton.dot(for: .noDevices, pageVisited: false) == .invite)
        #expect(DevicesRailButton.dot(for: .noDevices, pageVisited: true) == nil)
    }
}

@MainActor
struct DevicesCardTests {
    @Test
    func rowsSayWhetherADeviceIsLiveOrWhenItWasLastSeen() {
        typealias State = DevicesRailButton.Row.State
        #expect(State.syncing.dot == .syncing && State.syncing.isLive)
        #expect(State.connected.dot == .success && State.connected.label == "Up to date")
        #expect(State.oldPairing.dot == .warning && !State.oldPairing.isLive)
        #expect(State.notSeen.dot == nil && State.notSeen.label == "Not seen yet")
        #expect(State.lastSeen(Date()).dot == nil)
    }

    @Test
    func lastSeenIsJustNowUnderAMinute() {
        let now = Date()
        #expect(DevicesRailButton.lastSeen(now.addingTimeInterval(-30), now: now) == "Just now")
        let hourAgo = DevicesRailButton.lastSeen(now.addingTimeInterval(-3600), now: now)
        #expect(hourAgo != "Just now" && !hourAgo.isEmpty)
    }

    @Test
    func addDeviceIsTakenOnce() {
        let request = DevicesAddRequest.shared
        request.isPending = true
        #expect(request.take())
        #expect(!request.take())
        #expect(!request.isPending)
    }
}

struct LegacyPhonePairingGateTests {
    @Test
    func onlyAPhonePairedTheOldWayKeepsTheSixDigitRoutes() throws {
        let suite = "PhonePairingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!MobilePairingService.isLegacyPhonePaired(in: defaults))
        defaults.set(Data("{}".utf8), forKey: "mobileConnectPairedDevice")
        #expect(MobilePairingService.isLegacyPhonePaired(in: defaults))
        defaults.removeObject(forKey: "mobileConnectPairedDevice")
        #expect(!MobilePairingService.isLegacyPhonePaired(in: defaults))
    }
}
