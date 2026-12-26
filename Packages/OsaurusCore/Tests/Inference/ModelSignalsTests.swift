//
//  ModelSignalsTests.swift
//  osaurus
//
//  A class reading is measured only when every token the class resolved to
//  is a whole published marker; anything else is `.missing` with its reason.
//  Readings round-trip through JSON with an explicit status.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ModelSignalsTests {
    private func token(_ id: Int, _ marker: SignalMarkerMatch) -> SignalClassToken {
        SignalClassToken(tokenId: id, token: "t\(id)", marker: marker)
    }

    @Test func wholeMarkersAreMeasured() {
        let reading = LocalProbeModelSignalProvider.classReading(
            tokens: [token(1, .whole), token(2, .whole)], logprob: -2.5)
        #expect(reading == .measured(-2.5))
    }

    @Test func anyInexactTokenMakesTheClassMissing() {
        let reading = LocalProbeModelSignalProvider.classReading(
            tokens: [token(1, .whole), token(2, .inexact)], logprob: -0.1)
        #expect(reading.missingReason == "inexact class")
    }

    @Test func unverifiedTokenMakesTheClassMissing() {
        let reading = LocalProbeModelSignalProvider.classReading(tokens: [token(1, .unverified)], logprob: -0.1)
        #expect(reading.missingReason == "class token is not a published marker")
    }

    @Test func emptyOrNonFiniteClassIsMissing() {
        #expect(LocalProbeModelSignalProvider.classReading(tokens: [], logprob: -1).value == nil)
        #expect(LocalProbeModelSignalProvider.classReading(tokens: [token(1, .whole)], logprob: nil).value == nil)
        #expect(
            LocalProbeModelSignalProvider.classReading(tokens: [token(1, .whole)], logprob: -.infinity).value == nil)
    }

    @Test func readingsRoundTripWithStatus() throws {
        let readings: [SignalReading<Double>] = [.measured(-1.25), .missing(reason: "inexact class")]
        let data = try JSONEncoder().encode(readings)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"status\":\"measured\""))
        #expect(json.contains("\"status\":\"missing\""))
        #expect(try JSONDecoder().decode([SignalReading<Double>].self, from: data) == readings)
    }

    @Test func slotRoundTrips() throws {
        let slots: [SignalChoiceSlot] = [.continuation, .toolArgument(tool: "use_capability", argument: "name")]
        let data = try JSONEncoder().encode(slots)
        #expect(try JSONDecoder().decode([SignalChoiceSlot].self, from: data) == slots)
    }

    @Test func unavailableProviderIsAlwaysMissing() async {
        let provider = UnavailableModelSignalProvider(reason: "cloud lane has no probe")
        let prompt = SignalPrompt(modelId: "m", messages: [], tools: [], cacheChainId: nil)
        #expect(
            await provider.probeNextToken(prompt, topK: 4, classes: SignalTokenClass.allCases).missingReason
                == "cloud lane has no probe")
        #expect(
            await provider.probeChoice(prompt, candidates: ["a"], slot: .continuation).missingReason
                == "cloud lane has no probe")
    }
}
