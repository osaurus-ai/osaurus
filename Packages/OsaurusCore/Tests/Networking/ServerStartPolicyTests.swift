//
//  ServerStartPolicyTests.swift
//  OsaurusCoreTests
//
//  When Osaurus Opens and Start When Asked.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ServerStartPolicyTests {
    @Test func olderConfigurationsKeepStartingTheServer() throws {
        let json = #"{"port": 1337, "exposeToNetwork": false, "startAtLogin": false}"#
        let config = try JSONDecoder().decode(ServerConfiguration.self, from: Data(json.utf8))
        #expect(config.startServerOnLaunch)
        #expect(config.startServerWhenAsked)
        #expect(ServerConfiguration.default.startServerOnLaunch)
        #expect(ServerConfiguration.default.startServerWhenAsked)
    }

    @Test func startPolicyRoundTrips() throws {
        var config = ServerConfiguration.default
        config.startServerOnLaunch = false
        config.startServerWhenAsked = false
        let decoded = try JSONDecoder().decode(
            ServerConfiguration.self, from: JSONEncoder().encode(config))
        #expect(!decoded.startServerOnLaunch)
        #expect(!decoded.startServerWhenAsked)
    }

    @Test(arguments: [
        (true, true, false, true),
        (true, false, false, true),
        (false, true, false, false),
        (false, false, false, false),
        (false, true, true, true),
        (false, false, true, false),
        (true, false, true, true),
    ])
    func startsOnLaunch(onLaunch: Bool, whenAsked: Bool, launchedByCLI: Bool, expected: Bool) {
        var config = ServerConfiguration.default
        config.startServerOnLaunch = onLaunch
        config.startServerWhenAsked = whenAsked
        #expect(ServerController.startsOnLaunch(config, launchedByCLI: launchedByCLI) == expected)
    }
}
