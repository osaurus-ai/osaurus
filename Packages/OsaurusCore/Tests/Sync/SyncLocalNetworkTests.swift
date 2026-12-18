//
//  SyncLocalNetworkTests.swift
//  OsaurusCoreTests
//
//  What the pages say when macOS blocks Osaurus from the local network, by
//  Find Devices and what the Bonjour probe found.
//

import Foundation
import Network
import Testing
import dnssd

@testable import OsaurusCore

struct SyncLocalNetworkTests {
    @Test
    func onlyAPolicyDenialReadsAsDenied() {
        let denied = NWError.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
        #expect(LocalNetworkAccess.status(bonjourError: denied) == .denied)
        #expect(LocalNetworkAccess.status(bonjourError: .dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord))) == nil)
        #expect(LocalNetworkAccess.status(bonjourError: .posix(.ECONNREFUSED)) == nil)
    }

    @Test
    func theNoticeFollowsFindDevicesAndAccess() {
        let same = SyncConfiguration(networkMode: .localNetworkOnly)
        let anywhere = SyncConfiguration(networkMode: .anywhere)
        let off = SyncConfiguration(networkEnabled: false, networkMode: .localNetworkOnly)

        #expect(SyncStatusModel.localNetworkNotice(configuration: same, access: .denied) == .sameNetworkBlocked)
        #expect(SyncStatusModel.localNetworkNotice(configuration: anywhere, access: .denied) == .connectingThroughServers)
        #expect(SyncStatusModel.localNetworkNotice(configuration: off, access: .denied) == .none)
        for access in [LocalNetworkAccess.Status.allowed, .unknown] {
            #expect(SyncStatusModel.localNetworkNotice(configuration: same, access: access) == .none)
            #expect(SyncStatusModel.localNetworkNotice(configuration: anywhere, access: access) == .none)
        }
    }

    @MainActor
    @Test
    func aJoinThatTimesOutNamesTheBlockedLocalNetwork() {
        let blocked = SyncStatusModel.unreachableMessage(mode: .localNetworkOnly, access: .denied)
        #expect(blocked.contains("Local Network"))
        #expect(SyncStatusModel.unreachableMessage(mode: .localNetworkOnly) != blocked)
        #expect(SyncStatusModel.unreachableMessage(mode: .anywhere, access: .denied)
            == SyncStatusModel.unreachableMessage(mode: .anywhere))
    }
}
