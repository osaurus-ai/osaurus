//
//  UpdateChannelTests.swift
//  osaurusTests
//

import Foundation
import Sparkle
import Testing

@testable import OsaurusCore

struct UpdateChannelTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "update-channel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test func freshInstall_isStable_andANightlyBuildFollowsNightly() {
        withDefaults { defaults in
            #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.17") == .stable)
            #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.18-beta.1") == .stable)
            #expect(UpdateChannel.stored(in: defaults, appVersion: nil) == .stable)
            #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.18-nightly.4312") == .nightly)
        }
    }

    @Test func betaUpdatesUsers_stayOnBeta_untilTheyPickAChannel() {
        withDefaults { defaults in
            defaults.set(true, forKey: UpdateChannel.legacyBetaKey)
            #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.17") == .beta)
            #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.18-nightly.4312") == .beta)

            UpdateChannel.stable.store(in: defaults)
            #expect(defaults.object(forKey: UpdateChannel.legacyBetaKey) == nil)
            #expect(defaults.string(forKey: UpdateChannel.defaultsKey) == "stable")
            #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.18-nightly.4312") == .stable)
        }
    }

    @Test func betaUpdatesOff_isTheSameAsNeverChoosing() {
        withDefaults { defaults in
            defaults.set(false, forKey: UpdateChannel.legacyBetaKey)
            #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.17") == .stable)
            #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.18-nightly.4312") == .nightly)
        }
    }

    @Test func storedChoiceRoundTrips_andAnUnknownValueFallsBack() {
        withDefaults { defaults in
            for channel in UpdateChannel.allCases {
                channel.store(in: defaults)
                #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.17") == channel)
            }
            defaults.set("canary", forKey: UpdateChannel.defaultsKey)
            #expect(UpdateChannel.stored(in: defaults, appVersion: "1.0.17") == .stable)
        }
    }

    @Test func channelsAndFeeds() {
        #expect(UpdateChannel.stable.sparkleChannels == ["release"])
        #expect(UpdateChannel.beta.sparkleChannels == ["release", "beta"])
        #expect(UpdateChannel.nightly.sparkleChannels == ["release", "beta", "nightly"])
        #expect(UpdateChannel.stable.feedURL == "https://osaurus-ai.github.io/osaurus/appcast-next.xml")
        #expect(UpdateChannel.beta.feedURL == UpdateChannel.stable.feedURL)
        #expect(
            UpdateChannel.nightly.feedURL
                == "https://huggingface.co/datasets/OsaurusAI/osaurus-releases/resolve/main/nightly/appcast.xml")
    }

    /// The nightly build version (`<last stable>.<commit count>`, scripts/release/nightly.py)
    /// must sort above the stable it follows and below the next, under Sparkle's own
    /// comparator. A `-nightly.N` suffix would not: Sparkle stops at the first dash.
    @Test func sparkleOrdersNightlyBuildVersionsBetweenStables() {
        let comparator = SUStandardVersionComparator.default
        let ordered = ["1.0.17", "1.0.17.4312", "1.0.17.4313", "1.0.18", "1.0.18.4320", "1.1.0"]
        for (lower, higher) in zip(ordered, ordered.dropFirst()) {
            #expect(comparator.compareVersion(lower, toVersion: higher) == .orderedAscending, "\(lower) < \(higher)")
            #expect(comparator.compareVersion(higher, toVersion: lower) == .orderedDescending, "\(higher) > \(lower)")
        }
        #expect(
            comparator.compareVersion("1.0.18-nightly.5", toVersion: "1.0.18-nightly.6") == .orderedSame,
            "why nightlies need a numeric build version")
    }
}
