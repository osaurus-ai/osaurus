//
//  EvalTurnTelemetryTests.swift
//  OsaurusEvalsKitTests
//
//  Per-turn telemetry: cache share needs both counts, the request chain
//  flags a request that does not extend the previous one, missing readings
//  are counted with their reasons, and cache share is compared only between
//  arms with the same probe setting.
//

import Foundation
import OsaurusCore
import Testing

@testable import OsaurusEvalsKit

struct EvalTurnTelemetryTests {
    private func turn(
        prompt: Int?, cached: Int?, probes: Bool,
        next: SignalReading<NextTokenSignal>? = nil, extends: Bool? = nil
    ) -> EvalTurnTelemetry {
        EvalTurnTelemetry(
            promptTokens: prompt, cachedTokens: cached, completionTokens: nil, ttftMs: nil, latencyMs: nil,
            toolCalls: [], probesRan: probes, nextToken: next, choice: nil, requestSHA256: "",
            extendsPrevious: extends)
    }

    @Test
    func cacheShareNeedsBothCounts() {
        #expect(turn(prompt: 200, cached: 150, probes: false).cacheShare == 0.75)
        #expect(turn(prompt: 200, cached: nil, probes: false).cacheShare == nil)
        #expect(turn(prompt: nil, cached: 10, probes: false).cacheShare == nil)
    }

    @Test
    func requestChainFlagsABreak() {
        var chain = EvalRequestChain()
        let first = chain.record(Data("system|user1".utf8))
        let second = chain.record(Data("system|user1|assistant1|user2".utf8))
        let third = chain.record(Data("system|stub|user3".utf8))
        #expect(first.extendsPrevious == nil)
        #expect(second.extendsPrevious == true)
        #expect(third.extendsPrevious == false)
        #expect(first.sha256.count == 64)
        #expect(first.sha256 != second.sha256)
    }

    @Test
    func missingReadingsAreCountedWithReasons() {
        let aggregate = EvalTurnAggregate([
            turn(prompt: 100, cached: 0, probes: true, next: .missing(reason: "inexact class")),
            turn(prompt: 100, cached: 90, probes: true, next: .missing(reason: "inexact class")),
            turn(prompt: 100, cached: nil, probes: true, next: nil, extends: false),
        ])
        #expect(aggregate.nextToken.measured == 0)
        #expect(aggregate.nextToken.missingByReason == ["inexact class": 2])
        #expect(aggregate.nextToken.notTaken == 1)
        #expect(aggregate.cacheShareWithProbes.measuredTurns == 2)
        #expect(aggregate.cacheShareWithProbes.missingTurns == 1)
        #expect(aggregate.cacheShareWithProbes.share == 0.45)
        #expect(aggregate.extensionBreaks == 1)
    }

    @Test
    func armsCompareOnlyWithMatchingProbeSettings() {
        let probed = EvalTurnAggregate([turn(prompt: 100, cached: 80, probes: true)])
        let plain = EvalTurnAggregate([turn(prompt: 100, cached: 40, probes: false)])
        let mixed = EvalTurnAggregate([
            turn(prompt: 100, cached: 80, probes: true), turn(prompt: 100, cached: 40, probes: false),
        ])
        #expect(EvalCacheShareComparison.compare(probed, probed) == .comparable(lhs: 0.8, rhs: 0.8, probesOn: true))
        #expect(EvalCacheShareComparison.compare(plain, plain) == .comparable(lhs: 0.4, rhs: 0.4, probesOn: false))
        #expect(EvalCacheShareComparison.compare(probed, plain) == .probeSettingsDiffer(lhsProbedTurns: 1, rhsProbedTurns: 0))
        #expect(EvalCacheShareComparison.compare(mixed, probed) == .probeSettingsDiffer(lhsProbedTurns: 1, rhsProbedTurns: 1))
    }

    @Test
    func caseTelemetryWithoutTurnsStaysEmpty() throws {
        #expect(EvalCaseTelemetry().isEmpty)
        let json = try JSONEncoder().encode(EvalCaseTelemetry())
        #expect(String(decoding: json, as: UTF8.self) == "{}")
    }
}
