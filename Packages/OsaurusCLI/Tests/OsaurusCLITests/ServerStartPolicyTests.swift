import Foundation
import XCTest

@testable import OsaurusCLICore

/// The command line reads When Osaurus Opens / Start When Asked from the
/// app's server.json; a config written before they existed means "start".
final class ServerStartPolicyTests: XCTestCase {
    func testMissingKeysMeanStart() {
        let policy = Configuration.serverStartPolicy(from: Data(#"{"port": 1337}"#.utf8))
        XCTAssertEqual(policy, .init(onLaunch: true, whenAsked: true))
    }

    func testReadsBothSettings() {
        let json = #"{"startServerOnLaunch": false, "startServerWhenAsked": false}"#
        XCTAssertEqual(
            Configuration.serverStartPolicy(from: Data(json.utf8)), .init(onLaunch: false, whenAsked: false))
    }

    func testUnreadableConfigMeansStart() {
        XCTAssertEqual(
            Configuration.serverStartPolicy(from: Data("not json".utf8)), .init(onLaunch: true, whenAsked: true))
    }
}
