//
//  SandboxVmnetTests.swift
//
//  The sandbox's vmnet reservation: when one is reused or released, how a
//  refused pinned range is retried, and what the user reads when it fails.
//  The real-vmnet lane is opt-in (`OSAURUS_RUN_SANDBOX_VMNET=1`) because it
//  needs the virtualization entitlement or root. Without root, build the
//  tests, then run them under an entitled copy of the SwiftPM helper:
//
//    cp "$(xcrun --find swift | xargs dirname)/../libexec/swift/pm/swiftpm-testing-helper" /tmp/
//    codesign -s - -f --entitlements Packages/OsaurusEvals/osaurus-evals.entitlements \
//      /tmp/swiftpm-testing-helper
//    OSAURUS_RUN_SANDBOX_VMNET=1 /tmp/swiftpm-testing-helper --testing-library swift-testing \
//      --test-bundle-path "$PWD/Packages/OsaurusCore/.build/debug/OsaurusCoreTests.xctest/Contents/MacOS/OsaurusCoreTests" \
//      --filter SandboxVmnetLiveTests
//

import Foundation
import Synchronization
import Testing

@testable import OsaurusCore

private final class FakeReservation: SandboxVmnetReservation {
    let request: SandboxVmnetRequest
    init(_ request: SandboxVmnetRequest) { self.request = request }
}

private final class Attempts: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    /// Counts an attempt and returns its 1-based number.
    func next() -> Int { count.withLock { $0 += 1; return $0 } }
}

@Suite("Sandbox vmnet reservation")
struct SandboxVmnetTests {

    private static let pinned = SandboxVmnetRequest(
        mode: .shared, subnet: SandboxNetworkSubnet(address: 0x0AD5_4200, prefix: 24))
    private static let automatic = SandboxVmnetRequest(mode: .shared, subnet: nil)

    // MARK: - Slot

    @Test func sameRequestReusesTheHeldReservation() {
        var slot = SandboxVmnetSlot<FakeReservation>()
        let held = FakeReservation(Self.pinned)
        slot.hold(held)
        #expect(slot.reuse(for: Self.pinned) === held)
        #expect(slot.held === held)
    }

    @Test(arguments: [
        SandboxVmnetRequest(mode: .hostOnly, subnet: SandboxNetworkSubnet(address: 0x0AD5_4200, prefix: 24)),
        SandboxVmnetRequest(mode: .shared, subnet: SandboxNetworkSubnet(address: 0x0AD5_4500, prefix: 24)),
        SandboxVmnetRequest(mode: .shared, subnet: nil),
    ])
    func otherRequestReleasesBeforeCreating(_ request: SandboxVmnetRequest) {
        var slot = SandboxVmnetSlot<FakeReservation>()
        weak var dropped: FakeReservation?
        do {
            let held = FakeReservation(Self.pinned)
            dropped = held
            slot.hold(held)
        }
        #expect(slot.reuse(for: request) == nil)
        #expect(slot.held == nil)
        #expect(dropped == nil, "the old range must be free before the new create")
    }

    @Test func releaseEmptiesTheSlot() {
        var slot = SandboxVmnetSlot<FakeReservation>()
        slot.hold(FakeReservation(Self.automatic))
        slot.release()
        #expect(slot.held == nil)
        #expect(slot.reuse(for: Self.automatic) == nil)
    }

    // MARK: - Retry

    private func create(
        _ request: SandboxVmnetRequest,
        failing: Int,
        status: UInt32 = SandboxVmnetError.failure,
        attempts: Attempts
    ) async throws -> FakeReservation {
        try await SandboxVmnetSlot<FakeReservation>.create(
            request, retryingFor: .milliseconds(500), interval: .milliseconds(5)
        ) { request in
            if attempts.next() <= failing { throw SandboxVmnetError(status: status) }
            return FakeReservation(request)
        }
    }

    @Test func pinnedRangeStillHeldIsRetriedUntilFree() async throws {
        let attempts = Attempts()
        let reservation = try await create(Self.pinned, failing: 3, attempts: attempts)
        #expect(reservation.request == Self.pinned)
        #expect(attempts.value == 4)
    }

    @Test func busySharingServiceIsRetried() async throws {
        let attempts = Attempts()
        _ = try await create(Self.pinned, failing: 1, status: SandboxVmnetError.sharingServiceBusy, attempts: attempts)
        #expect(attempts.value == 2)
    }

    @Test func pinnedRangeGivesUpAfterTheWindow() async {
        let attempts = Attempts()
        let start = ContinuousClock.now
        await #expect(throws: SandboxVmnetError(status: SandboxVmnetError.failure)) {
            _ = try await create(Self.pinned, failing: .max, attempts: attempts)
        }
        #expect(attempts.value > 1)
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func permanentStatusIsNotRetried() async {
        let attempts = Attempts()
        await #expect(throws: SandboxVmnetError(status: SandboxVmnetError.invalidAccess)) {
            _ = try await create(Self.pinned, failing: .max, status: SandboxVmnetError.invalidAccess, attempts: attempts)
        }
        #expect(attempts.value == 1)
    }

    @Test func automaticIsNotRetried() async {
        let attempts = Attempts()
        await #expect(throws: SandboxVmnetError.self) {
            _ = try await create(Self.automatic, failing: .max, attempts: attempts)
        }
        #expect(attempts.value == 1)
    }

    // MARK: - Failure text

    @Test func refusedRangeNamesTheHostNetworkItOverlaps() throws {
        let subnet = try SandboxNetworkSubnet.parse("10.213.66.0/24")
        let vpn = try SandboxNetworkSubnet.parse("10.213.0.0/16")
        let lan = try SandboxNetworkSubnet.parse("192.168.66.0/24")
        let reason = SandboxVmnetError.reason(
            status: SandboxVmnetError.failure, subnet: subnet, hostNetworks: [lan, vpn])
        #expect(reason == "It overlaps 10.213.0.0/16 on this Mac.")
    }

    @Test func refusedRangeWithNoOverlapSaysItIsInUse() throws {
        let subnet = try SandboxNetworkSubnet.parse("10.213.66.0/24")
        let lan = try SandboxNetworkSubnet.parse("192.168.66.0/24")
        let reason = SandboxVmnetError.reason(
            status: SandboxVmnetError.failure, subnet: subnet, hostNetworks: [lan])
        #expect(reason.contains("in use"))
        #expect(!reason.contains("vmnet_return_t"))
        let message = SandboxError.networkSubnet(subnet.description, reason: reason).errorDescription ?? ""
        #expect(message.hasPrefix("The sandbox subnet 10.213.66.0/24 couldn't be used: macOS reports"))
    }

    @Test func otherStatusesGetTheirOwnText() throws {
        let subnet = try SandboxNetworkSubnet.parse("10.213.66.0/24")
        func reason(_ status: UInt32) -> String {
            SandboxVmnetError.reason(status: status, subnet: subnet, hostNetworks: [])
        }
        #expect(reason(SandboxVmnetError.invalidAccess).contains("denied"))
        #expect(reason(SandboxVmnetError.sharingServiceBusy).contains("busy"))
        #expect(reason(1003) == "macOS couldn't create the network (vmnet status 1003).")
    }

    @Test func automaticFailureKeepsTheVmnetTelemetryClass() {
        let error = SandboxVmnetError(status: SandboxVmnetError.failure)
        #expect(SandboxToolRegistrar.failureErrorClass(for: error) == "sdk_vmnet")
    }
}

// MARK: - Real vmnet

private let isVmnetLaneEnabled = ProcessInfo.processInfo.environment["OSAURUS_RUN_SANDBOX_VMNET"] == "1"

/// Issue 3732: a pinned Subnet must start again after every stop.
@Suite(
    "Sandbox vmnet reservation (real vmnet)",
    .serialized,
    .disabled(if: !isVmnetLaneEnabled, "Set OSAURUS_RUN_SANDBOX_VMNET=1; needs the virtualization entitlement or root.")
)
struct SandboxVmnetLiveTests {
    private static let pinned = SandboxVmnetRequest(
        mode: .shared, subnet: SandboxNetworkSubnet(address: 0x0AD5_FA00, prefix: 24))

    @Test func pinnedRangeIsReusableAfterEveryRelease() async throws {
        guard #available(macOS 26, *) else { return }
        for _ in 0 ..< 5 {
            let vmnet = try await SandboxManager.makeVmnet(Self.pinned)
            #expect(vmnet.subnet == Self.pinned.subnet)
            #expect(vmnet.gateway == "10.213.250.1")
            #expect(vmnet.podAddress == "10.213.250.2")
            _ = try vmnet.podInterface()
        }
    }

    @Test func modeChangeOnTheSameRange() async throws {
        guard #available(macOS 26, *) else { return }
        _ = try await SandboxManager.makeVmnet(Self.pinned)
        let hostOnly = SandboxVmnetRequest(mode: .hostOnly, subnet: Self.pinned.subnet)
        let vmnet = try await SandboxManager.makeVmnet(hostOnly)
        #expect(vmnet.subnet == Self.pinned.subnet)
    }

    @Test func heldRangeIsRefusedWithReadableText() async throws {
        guard #available(macOS 26, *) else { return }
        let held = try await SandboxManager.makeVmnet(Self.pinned)
        do {
            _ = try await SandboxManager.makeVmnet(Self.pinned)
            Issue.record("a range this process still holds must be refused")
        } catch let SandboxError.networkSubnet(value, reason) {
            #expect(value == "10.213.250.0/24")
            #expect(!reason.contains("vmnet_return_t"))
        }
        withExtendedLifetime(held) {}
    }

    @Test func automaticRangeDoesNotClimbAfterRelease() async throws {
        guard #available(macOS 26, *) else { return }
        let first = try await SandboxManager.makeVmnet(SandboxVmnetRequest(mode: .shared, subnet: nil)).subnet
        let second = try await SandboxManager.makeVmnet(SandboxVmnetRequest(mode: .shared, subnet: nil)).subnet
        #expect(first == second)
    }
}
