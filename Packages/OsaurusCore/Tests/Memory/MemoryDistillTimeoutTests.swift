//
//  MemoryDistillTimeoutTests.swift
//
//  Memory → Settings → Distillation Timeout (#3976) reaches the model call.
//

import Foundation
import Testing
import os

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct MemoryDistillTimeoutTests {
    private typealias Fixture = MemorySourceFixture

    @Test(arguments: [nil, 180])
    func theSavedTimeoutReachesTheModelCall(saved: Int?) async throws {
        try await Fixture.run(.router, reply: { _ in Fixture.reply() }) { _ in
            if let saved {
                var config = MemoryConfigurationStore.load()
                config.distillTimeoutSeconds = saved
                MemoryConfigurationStore.save(config)
                // Read back from disk, as after a relaunch.
                MemoryConfigurationStore.invalidateCache()
            }
            let used = OSAllocatedUnfairLock(initialState: [TimeInterval]())
            await MemoryService.shared.setTimedDistillGenerateOverrideForTests { _, _, timeout in
                used.withLock { $0.append(timeout) }
                return Fixture.reply()
            }
            let conversation = UUID()
            try await Fixture.record("The dentist is Dr. Vale.", in: conversation, turn: nil)
            await Fixture.distill(conversation)
            #expect(used.withLock { $0 } == [TimeInterval(saved ?? 60)])
        }
    }

    @Test func aConfigSavedBeforeTheSettingKeepsTheDefault() throws {
        let old = Data(#"{"enabled": true, "consolidationIntervalHours": 12}"#.utf8)
        let config = try JSONDecoder().decode(MemoryConfiguration.self, from: old)
        #expect(config.distillTimeoutSeconds == 60)
        #expect(config.consolidationIntervalHours == 12)
    }
}
