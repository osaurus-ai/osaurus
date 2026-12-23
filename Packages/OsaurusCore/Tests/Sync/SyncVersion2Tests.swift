//
//  SyncVersion2Tests.swift
//  OsaurusCoreTests
//
//  Account version 2 without a network: the switch that offers the upgrade,
//  what the upgrade card shows, where the root comes from, and every screen
//  and error of Add Device on both pairing routes.
//

import CryptoKit
import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

struct SyncVersion2Tests {
    // MARK: - The switch

    @Test
    func nightlyBuildsOfferTheUpgradeAndReleaseBuildsDont() {
        #expect(SyncVersion2.offeredByDefault(appVersion: "1.0.18-nightly.4312"))
        #expect(!SyncVersion2.offeredByDefault(appVersion: "1.0.18"))
        #expect(!SyncVersion2.offeredByDefault(appVersion: "1.0.18-beta.2"))
        #expect(!SyncVersion2.offeredByDefault(appVersion: nil))
    }

    @Test
    func theDeveloperSettingOverridesTheBuild() {
        var configuration = SyncConfiguration()
        #expect(SyncVersion2.isOffered(configuration, appVersion: "1.0.18-nightly.1"))
        #expect(!SyncVersion2.isOffered(configuration, appVersion: "1.0.18"))
        configuration.offersAccountVersion2 = true
        #expect(SyncVersion2.isOffered(configuration, appVersion: "1.0.18"))
        configuration.offersAccountVersion2 = false
        #expect(!SyncVersion2.isOffered(configuration, appVersion: "1.0.18-nightly.1"))

        for choice in SyncVersion2.Choice.allCases {
            #expect(SyncVersion2.Choice(choice.override) == choice)
        }
        #expect(SyncVersion2.Choice.buildDefault.override == nil)
    }

    @Test
    func anUnsetOverrideStaysOutOfTheSettingsFile() throws {
        let old = Data(#"{"networkEnabled":true,"networkMode":"localNetworkOnly"}"#.utf8)
        let decoded = try JSONDecoder().decode(SyncConfiguration.self, from: old)
        #expect(decoded.offersAccountVersion2 == nil)
        let encoded = String(decoding: try JSONEncoder().encode(SyncConfiguration()), as: UTF8.self)
        #expect(!encoded.contains("offersAccountVersion2"))

        let forced = SyncConfiguration(offersAccountVersion2: false)
        let roundTrip = try JSONDecoder().decode(SyncConfiguration.self, from: JSONEncoder().encode(forced))
        #expect(roundTrip.offersAccountVersion2 == false)
    }

    // MARK: - The upgrade card

    private let oldMac = UpgradeBlocker(device: "a", name: "Old Mac", platform: "macOS", lastSeenMs: nil)

    private func card(
        offered: Bool = true, isOpen: Bool = true, revoked: Bool = false, needsReset: Bool = false, version: UInt32? = 1,
        blockers: [UpgradeBlocker] = [], holds: Bool = false, revealed: [String] = []
    ) -> SyncVersion2.Card {
        SyncVersion2.card(
            offered: offered, isOpen: isOpen, revoked: revoked, needsReset: needsReset, accountVersion: version,
            blockers: blockers, holdsUnsavedPhrase: holds, revealed: revealed)
    }

    @Test
    func theCardOffersTheUpgradeOnlyOnAnOpenVersionOneAccountWithTheSwitchOn() {
        #expect(card() == .ready)
        #expect(card(offered: false) == .hidden)
        #expect(card(offered: false, blockers: [oldMac]) == .hidden)
        #expect(card(isOpen: false) == .hidden)
        #expect(card(revoked: true) == .hidden)
        #expect(card(version: nil) == .hidden)
    }

    @Test
    func aReleaseBuildHidesOnlyTheOfferNotAnAccountAlreadyOnVersionTwo() {
        let offered = SyncVersion2.isOffered(SyncConfiguration(), appVersion: "1.0.23")
        #expect(!offered)
        #expect(card(offered: offered) == .hidden)
        #expect(card(offered: offered, version: 2, holds: true) == .savePhrase([]))
        #expect(card(offered: offered, version: 2) == .hidden)
    }

    @Test
    func devicesOnOldBuildsBlockTheUpgradeByName() {
        #expect(card(blockers: [oldMac]) == .blocked([oldMac]))
    }

    @Test
    func theNewPhraseStaysUpUntilSavedWhateverTheSwitch() {
        let words = (1...24).map { "word\($0)" }
        #expect(card(version: 2, holds: true, revealed: words) == .savePhrase(words))
        #expect(card(offered: false, version: 2, holds: true) == .savePhrase([]))
        #expect(card(version: 2) == .hidden)
        #expect(card(offered: false, version: 2) == .hidden)
    }

    @Test
    func anAccountToStartOverFromDoesNotAskToSaveItsPhrase() {
        let words = (1...24).map { "word\($0)" }
        #expect(card(needsReset: true, version: 2, holds: true) == .hidden)
        #expect(card(needsReset: true, version: 2, holds: true, revealed: words) == .hidden)
    }

    @Test
    func aBlockerUnseenForThirtyDaysIsOfferedForRemoval() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ms = { (days: Double) in UInt64((now.timeIntervalSince1970 - days * 86_400) * 1000) }
        #expect(SyncVersion2.isStale(oldMac, now: now))
        #expect(SyncVersion2.isStale(UpgradeBlocker(device: "b", name: "B", platform: "iOS", lastSeenMs: ms(31)), now: now))
        #expect(!SyncVersion2.isStale(UpgradeBlocker(device: "c", name: "C", platform: "iOS", lastSeenMs: ms(2)), now: now))
        let recent = UpgradeBlocker(device: "c", name: "C", platform: "iOS", lastSeenMs: ms(2))
        #expect(SyncUpgradeCard.blockerDetail(recent, now: now).hasSuffix("Update Osaurus on it, then open it."))
        #expect(SyncUpgradeCard.blockerDetail(oldMac, now: now) == "Mac · Not seen yet. Remove it if you no longer use it.")
    }

    @Test
    func iSavedItWaitsForTheTickAndAllTwentyFourWords() {
        let words = (1...24).map { "w\($0)" }
        #expect(!SyncVersion2.canConfirmPhrase(words: words, ticked: false))
        #expect(SyncVersion2.canConfirmPhrase(words: words, ticked: true))
        #expect(!SyncVersion2.canConfirmPhrase(words: [], ticked: true))
    }

    @Test
    func aBlockedUpgradeSaysToUpdateTheDevice() {
        let blocked = SyncError.InvalidInput(
            code: SyncErrorCode.invalidInput,
            detail: "\"Old Mac\" must update and connect before the account can be upgraded, or be removed")
        #expect(SyncVersion2.upgradeFailureMessage(blocked).hasPrefix("A device still needs the latest Osaurus."))
        let other = SyncError.Storage(code: SyncErrorCode.storage, detail: "disk")
        #expect(SyncVersion2.upgradeFailureMessage(other) == other.userMessage)
    }

    // MARK: - The root

    /// HKDF-SHA256(ikm: 0x00…0x1f, no salt, info "osaurus-sync/root/v2"), computed outside Swift.
    private static let rootVector = "1ed013228660f6a2437b817d80b6acfc58dd2afe9551df6365492b2836a83ead"

    @Test
    func theRootComesFromTheWalletUnderItsOwnInfo() throws {
        let master = Data(0..<32)
        let root = SyncWalletLink.rootEntropy(masterKey: master)
        #expect(root.map { String(format: "%02x", $0) }.joined() == Self.rootVector)
        let independent = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: master), info: Data("osaurus-sync/root/v2".utf8), outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
        #expect(root == independent)
        #expect(SyncWalletLink.rootDerivationInfo == "osaurus-sync/root/v2")

        // Never the version 1 user secret's derivation.
        let rootWords = try MasterKeyMnemonic.mnemonic(forKey: root)
        #expect(rootWords != (try SyncWalletLink.phrase(masterKey: master)))

        let (entropy, source) = try SyncVersion2.rootEntropy(masterKey: master)
        #expect(entropy == root)
        #expect(source == .wallet)
    }

    @Test
    func withoutAWalletTheRootIsFreshRandomness() throws {
        let (a, sourceA) = try SyncVersion2.rootEntropy(masterKey: nil)
        let (b, _) = try SyncVersion2.rootEntropy(masterKey: nil)
        #expect(sourceA == .random)
        #expect(a.count == 32)
        #expect(a != b)
    }

    // MARK: - Add Device

    private static let qr = PairingOffer(
        payload: "osaurus-pair:4:host:secret", code: "secret", device: "host", typedCode: "482913")
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func offering() -> SyncAddDevice {
        var flow = SyncAddDevice()
        #expect(flow.screen == .preparing)
        flow.offerReady(Self.qr, now: Self.now)
        return flow
    }

    private func names(_ key: String) -> String? { key == "phone" ? "Tom's iPhone" : nil }

    private func asked(_ flow: inout SyncAddDevice, digits: Bool = true, role: DeviceRole = .admin, platform: Platform = .macOs) {
        flow.apply(.pairingApproval(device: "phone", name: "Studio Mac", platform: platform, role: role, enterDigits: digits), deviceName: names)
    }

    private func offer(_ flow: SyncAddDevice) -> SyncAddDevice.Offer? {
        if case let .offer(offer) = flow.screen { return offer }
        return nil
    }

    private func approval(_ flow: SyncAddDevice) -> SyncAddDevice.Approval? {
        if case let .approval(approval) = flow.screen { return approval }
        return nil
    }

    private func closed(_ flow: SyncAddDevice) -> (message: String, canRetry: Bool)? {
        if case let .closed(message, canRetry) = flow.screen { return (message, canRetry) }
        return nil
    }

    @Test
    func theOfferShowsTheTypedCodeForTwoMinutes() throws {
        let flow = offering()
        let open = try #require(offer(flow))
        #expect(open.offer.typedCode == "482913")
        #expect(SyncAddDevice.grouped("482913") == "482 913")
        #expect(open.expiresAt == Self.now.addingTimeInterval(120))
        #expect(open.attemptsLeft == 5)
        #expect(open.notice == nil)
        #expect(SyncAddDevice.offerTTLMs == 120_000)
        #expect(flow.isOfferOpen)
    }

    @Test
    func theQRRouteAsksForTheDigits() throws {
        var flow = offering()
        asked(&flow)
        var shown = try #require(approval(flow))
        #expect(shown.enterDigits)
        #expect(!SyncAddDevice.canApprove(shown))

        flow.setDigits("48 29-13 7")
        shown = try #require(approval(flow))
        #expect(shown.digits == "482913")
        #expect(SyncAddDevice.canApprove(shown))
    }

    @Test
    func theTypedRouteNeedsNoDigits() throws {
        var flow = offering()
        asked(&flow, digits: false, role: .member, platform: .ios)
        let shown = try #require(approval(flow))
        #expect(!shown.enterDigits)
        #expect(SyncAddDevice.canApprove(shown))
        #expect(SyncDevicePlatform(shown.platform) == .iPhone)
    }

    @Test
    func approvingWaitsForTheNewDeviceThenItsAdded() {
        var flow = offering()
        asked(&flow)
        flow.setDigits("482913")
        flow.approved()
        guard case let .waiting(name, _) = flow.screen else {
            Issue.record("expected waiting, got \(flow.screen)")
            return
        }
        #expect(name == "Studio Mac")
        flow.apply(.paired(device: "phone"), deviceName: names)
        #expect(flow.screen == .paired(name: "Tom's iPhone"))
        flow.apply(.pairingOfferClosed(reason: "a device was paired"), deviceName: names)
        #expect(flow.screen == .paired(name: "Tom's iPhone"))
        #expect(!flow.isOfferOpen)
    }

    @Test
    func wrongDigitsGoBackToTheOfferAndCountAnAttempt() throws {
        var flow = offering()
        asked(&flow)
        flow.setDigits("000000")
        flow.approved()
        flow.apply(.pairingFailed(reason: "the digits typed don't match the new device's"), deviceName: names)
        let back = try #require(offer(flow))
        #expect(back.attemptsUsed == 1)
        #expect(back.notice == "The digits didn't match. Scan the code again on the new device. 4 attempts left on this code.")
        #expect(back.offer == Self.qr)

        // The next device's approval starts clean.
        asked(&flow)
        #expect(approval(flow)?.notice == nil)
        #expect(approval(flow)?.digits == "")
        #expect(approval(flow)?.offer.attemptsUsed == 1)
    }

    @Test
    func theAttemptsCountDownToTheLastOne() throws {
        var flow = offering()
        for _ in 0..<4 {
            asked(&flow, digits: false)
            flow.apply(.pairingFailed(reason: "the pairing code didn't match"), deviceName: names)
        }
        let open = try #require(offer(flow))
        #expect(open.attemptsLeft == 1)
        #expect(open.notice == "Wrong code. The new device can type it again. 1 attempt left on this code.")
        asked(&flow, digits: false)
        flow.apply(.pairingFailed(reason: "the pairing code didn't match"), deviceName: names)
        #expect(offer(flow)?.attemptsLeft == 0)
        #expect(offer(flow)?.notice == "Wrong code. The new device can type it again.")
        flow.apply(.pairingOfferClosed(reason: "too many pairing attempts"), deviceName: names)
        let shut = try #require(closed(flow))
        #expect(shut.message == "Too many attempts.")
        #expect(shut.canRetry)
    }

    @Test
    func digitsThatArentSixKeepTheScreenWithoutUsingAnAttempt() throws {
        var flow = offering()
        asked(&flow)
        flow.setDigits("123")
        flow.approveFailed(SyncError.InvalidInput(code: SyncErrorCode.invalidInput, detail: "six digits"))
        let shown = try #require(approval(flow))
        #expect(shown.notice == "Type the six digits shown on Studio Mac.")
        #expect(shown.offer.attemptsUsed == 0)
        flow.setDigits("1234")
        #expect(approval(flow)?.notice == nil)
    }

    @Test
    func localizedDigitsCountAsTyped() throws {
        var flow = offering()
        asked(&flow)
        // Arabic-Indic, Persian, Devanagari, fullwidth, and ASCII with spaces and dashes.
        for typed in ["٤٨٢٩١٣", "۴۸۲۹۱۳", "४८२९१३", "４８２９１３", "48 29-13"] {
            flow.setDigits(typed)
            let shown = try #require(approval(flow))
            #expect(shown.digits.count == 6, "\(typed)")
            #expect(SyncAddDevice.canApprove(shown), "\(typed)")
        }
        flow.setDigits("٤٨٢٩١٣")
        #expect(approval(flow)?.digits == "٤٨٢٩١٣")
        // Numbers no number pad types as digits never reach the core.
        flow.setDigits("½①x4²8")
        #expect(approval(flow)?.digits == "48")
    }

    @Test
    func aSecondApprovalKeepsWaiting() throws {
        let already = SyncError.InvalidInput(code: SyncErrorCode.invalidInput, detail: "already approved")
        var flow = offering()
        asked(&flow)
        flow.setDigits("482913")
        flow.approveFailed(already)
        guard case let .waiting(name, offer) = flow.screen else {
            Issue.record("expected waiting, got \(flow.screen)")
            return
        }
        #expect(name == "Studio Mac")
        #expect(offer.attemptsUsed == 0)

        var typed = offering()
        asked(&typed, digits: false, role: .member, platform: .ios)
        typed.approveFailed(already)
        guard case .waiting = typed.screen else {
            Issue.record("expected waiting, got \(typed.screen)")
            return
        }
    }

    @Test
    func nothingWaitingAnyMoreClosesTheScreen() throws {
        var flow = offering()
        asked(&flow)
        flow.approveFailed(SyncError.Pairing(code: SyncErrorCode.pairing, detail: "nothing waiting"))
        let shut = try #require(closed(flow))
        #expect(shut.canRetry)
        #expect(!flow.isOfferOpen)
    }

    @Test
    func decliningClosesTheWholeOffer() {
        var flow = offering()
        asked(&flow)
        flow.declined()
        #expect(closed(flow)?.message == "Pairing was declined.")
    }

    @Test
    func everyReasonInTheGuideGetsItsWords() {
        let table: [(String, String)] = [
            ("the digits typed don't match the new device's", "The digits didn't match. Scan the code again on the new device."),
            ("the pairing code didn't match", "Wrong code. The new device can type it again."),
            (
                "pairing with a typed code works only on the same local network",
                "Typed codes work only on the same network, not over a VPN. Scan the QR code instead."
            ),
            ("another device is being paired", "Another device is pairing. Try again in a moment."),
            ("invalid or expired code", "That code has expired or been used up. Ask for a new one."),
            ("too many pairing attempts", "Too many attempts."),
            ("the pairing code expired", "The code expired."),
            ("the pairing code expired before pairing finished", "The code expired."),
            ("pairing was declined", "Pairing was declined."),
            ("pairing was declined on the new device", "Pairing was declined."),
            ("pairing was declined on the other device", "Pairing was declined on the other device."),
            ("pairing was cancelled on the other device", "Pairing was cancelled on the other device."),
            ("a check nobody expected", "a check nobody expected"),
        ]
        for (reason, words) in table {
            #expect(SyncAddDevice.message(for: reason) == words, "\(reason)")
        }
    }

    @Test
    func aMidAttemptPathChangeKeepsTheOfferOpen() throws {
        var flow = offering()
        asked(&flow, digits: false)
        flow.approved()
        flow.apply(.pairingFailed(reason: "pairing with a typed code works only on the same local network"), deviceName: names)
        let back = try #require(offer(flow))
        #expect(back.notice?.hasPrefix("Typed codes work only on the same network") == true)
        #expect(back.attemptsUsed == 1)
    }

    @Test
    func anExpiredCodeOffersANewOne() throws {
        var flow = offering()
        asked(&flow)
        flow.approved()
        flow.apply(.pairingFailed(reason: "the pairing code expired before pairing finished"), deviceName: names)
        #expect(closed(flow)?.message == "The code expired.")
        #expect(closed(flow)?.canRetry == true)

        var idle = offering()
        idle.apply(.pairingOfferClosed(reason: "the pairing code expired"), deviceName: names)
        #expect(closed(idle)?.message == "The code expired.")

        var counted = offering()
        counted.offerTimedOut(now: Self.now.addingTimeInterval(60))
        #expect(offer(counted) != nil)
        counted.offerTimedOut(now: Self.now.addingTimeInterval(121))
        #expect(closed(counted)?.message == "The code expired.")
    }

    @Test
    func theOtherSideDecliningEndsIt() {
        var flow = offering()
        asked(&flow)
        flow.approved()
        flow.apply(.pairingFailed(reason: "pairing was declined on the other device"), deviceName: names)
        #expect(closed(flow)?.message == "Pairing was declined on the other device.")

        var declined = offering()
        declined.apply(.pairingOfferClosed(reason: "pairing was declined on the new device"), deviceName: names)
        #expect(closed(declined)?.message == "Pairing was declined.")
    }

    @Test
    func onlyTheMainDeviceCanOffer() {
        var flow = SyncAddDevice()
        flow.offerFailed(SyncError.PermissionDenied(code: SyncErrorCode.permissionDenied, detail: "not the main device"))
        #expect(flow.screen == .notMainDevice)
        #expect(!flow.isOfferOpen)

        // Any other failure can be tried again.
        var other = SyncAddDevice()
        other.offerFailed(SyncError.Pairing(code: SyncErrorCode.pairing, detail: "busy"))
        #expect(closed(other)?.canRetry == true)
    }

    @Test
    func eventsWithNothingOpenAreIgnored() {
        var flow = SyncAddDevice()
        flow.apply(.pairingFailed(reason: "the pairing code didn't match"), deviceName: names)
        flow.apply(.pairingApproval(device: "x", name: "X", platform: .ios, role: .member, enterDigits: true), deviceName: names)
        flow.apply(.paired(device: "phone"), deviceName: names)
        #expect(flow.screen == .preparing)
    }

    // MARK: - Joining a version 2 account from this Mac

    @Test @MainActor
    func aVersion2CodeIsTypedOnTheOtherDevice() {
        #expect(SyncStatusModel.isGrantPairing("osaurus-pair:4:abc:def"))
        #expect(!SyncStatusModel.isGrantPairing("osaurus-pair:2:abc:def"))
        #expect(
            SyncStatusModel.pairingFailureMessage("the digits typed don't match the new device's")
                == "The digits typed on the other device didn't match. Show a new code there and paste its link again.")
    }

    // MARK: - Push

    @Test
    func aMemberIsWhatTheCoreSaysAndNothingElse() {
        func status(admin: String?, me: AccountStanding = .active, mainIsMe: Bool = false) -> AccountStatus {
            var status = SyncAccountStatusSample.status
            status.admin = admin
            status.standing = me
            status.members = [SyncAccountStatusSample.member("me", isAdmin: mainIsMe, isSelf: true)]
            return status
        }
        #expect(SyncVersion2.isMember(status(admin: "pc")))
        #expect(!SyncVersion2.isMember(status(admin: "me", mainIsMe: true)))
        // No main device to name: not read yet, no account log, or a conflict.
        #expect(!SyncVersion2.isMember(nil))
        #expect(!SyncVersion2.isMember(status(admin: nil)))
        #expect(!SyncVersion2.isMember(status(admin: "pc", me: .removed)))
    }

    @Test
    func aConflictShowsEachListAsTheCoreReportsIt() {
        var status = SyncAccountStatusSample.status
        let name = { (key: String) in ["mac": "Mac Studio", "phone": "Tom's iPhone"][key] }
        #expect(SyncVersion2.conflictLists(nil, name: name).isEmpty)
        #expect(SyncVersion2.conflictLists(status, name: name).isEmpty)

        status.inConflict = true
        status.admin = nil
        status.branches = [
            AccountBranch(id: "a", root: "r1", writer: "mac", admin: "mac", devices: ["mac", "phone"]),
            AccountBranch(id: "b", root: "r2", writer: "pc", admin: "pc", devices: ["pc"]),
            AccountBranch(id: "c", root: "r3", writer: nil, admin: nil, devices: nil),
            AccountBranch(id: "d", root: "r4", writer: nil, admin: "mac", devices: []),
        ]
        let lists = SyncVersion2.conflictLists(status, name: name)
        #expect(lists.map(\.id) == ["a", "b", "c", "d"])
        #expect(lists.map(\.title) == ["List 1", "List 2", "List 3", "List 4"])
        #expect(lists[0].detail == "Devices: Mac Studio and Tom's iPhone\nMain device: Mac Studio\nWritten by: Mac Studio")
        #expect(lists[1].detail.contains("Devices: an unknown device"))
        #expect(lists[2].detail == "Its devices aren't known: there are too many lists.")
        #expect(lists[3].detail == "No devices\nMain device: Mac Studio")
        // No device is the main one, or a member, while the lists disagree.
        #expect(!SyncVersion2.isMember(status))
    }

    @Test
    func startingOverIsOfferedOnlyWhenTheCoreSaysSo() {
        var status = SyncAccountStatusSample.status
        #expect(SyncVersion2.startOver(nil, isPairing: false) == nil)
        #expect(SyncVersion2.startOver(status, isPairing: false) == nil)
        // A list that didn't load isn't an account without one.
        status.log = .failed
        #expect(SyncVersion2.startOver(status, isPairing: false) == nil)
        status.log = .missing
        status.pairingUnfinished = true
        #expect(SyncVersion2.startOver(status, isPairing: false) == .pairingUnfinished)
        #expect(SyncVersion2.startOver(status, isPairing: true) == nil)
        status.needsReset = true
        #expect(SyncVersion2.startOver(status, isPairing: false) == .earlierBeta)
    }

    @Test
    func pushGoesToTheVersionsPath() {
        #expect(SyncWorkflowPush.sendPath(accountVersion: 1) == "v1/send")
        #expect(SyncWorkflowPush.sendPath(accountVersion: 2) == "v2/send")
    }

    // MARK: - After a removal

    private func device(_ id: String, addedBy: String? = nil, revoked: Bool = false, pending: Bool = false, isSelf: Bool = false)
        -> Device
    {
        Device(
            id: id, user: "u", name: id, platform: "iOS", lastSeenMs: nil, revoked: revoked, isSelf: isSelf,
            role: .member, addedBy: addedBy, addedMs: nil, pending: pending)
    }

    @Test
    func devicesARemovedDeviceStillVouchesForAreFlagged() {
        let devices = [
            device("mac", isSelf: true),
            device("pc", addedBy: "mac", revoked: true),
            device("phone", addedBy: "pc"),
            device("pad", addedBy: "mac"),
            device("watch", addedBy: "pc", revoked: true),
            device("waiting", addedBy: "pc", pending: true),
            device("legacy"),
        ]
        #expect(SyncVersion2.notRegranted(devices).map(\.id) == ["phone"])
        #expect(SyncVersion2.notRegranted(devices.filter { $0.id != "pc" }).isEmpty)
    }

    @Test
    func theWarningNamesTheDevices() {
        #expect(SyncVersion2.notRegrantedMessage(["Tom's iPhone"]).hasPrefix("Tom's iPhone was added by a device you removed."))
        #expect(
            SyncVersion2.notRegrantedMessage(["Tom's iPhone", "iPad"])
                .hasPrefix("Tom's iPhone and iPad were added by a device you removed."))
    }

    // MARK: - Pending devices

    @Test
    func aRecoveredDeviceSaysWhenItGetsTheChats() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let device = Device(
            id: "p", user: "u", name: "Unknown iPad", platform: "iOS", lastSeenMs: nil, revoked: false, isSelf: false,
            role: .member, addedBy: nil, addedMs: nil, pending: true)
        let pending = PendingDevice(
            device: "p", name: "Unknown iPad", platform: .ios, role: .member, recovery: true,
            firstSeenMs: UInt64(now.timeIntervalSince1970 * 1000),
            untilMs: UInt64((now.timeIntervalSince1970 + 72 * 3600) * 1000))
        let detail = SyncPendingSection.detail(device, pending: pending, now: now)
        #expect(detail.hasPrefix("iPhone · Recovered with your recovery phrase · Gets your chats "))
        #expect(SyncPendingSection.detail(device, pending: nil, now: now).hasSuffix("Waiting for approval"))
    }
}

/// An account status to change for a test: a loaded log and an account in order.
enum SyncAccountStatusSample {
    static var status: AccountStatus {
        AccountStatus(
            log: .loaded, needsReset: false, pairingUnfinished: false, standing: .active, admin: "me",
            members: [], inConflict: false, branches: [], unseenRemovals: [], unseenAdmissions: [], checkpoint: nil)
    }

    static func member(_ device: String, name: String? = nil, isAdmin: Bool = false, isSelf: Bool = false) -> AccountMember {
        AccountMember(
            device: device, name: name, platform: nil, standing: .active, isAdmin: isAdmin, isSelf: isSelf,
            addedBy: nil, addedMs: nil)
    }
}
