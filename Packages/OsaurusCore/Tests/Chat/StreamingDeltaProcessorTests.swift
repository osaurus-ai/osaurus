//
//  StreamingDeltaProcessorTests.swift
//  osaurusTests
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Streaming delta processor", .serialized)
@MainActor
struct StreamingDeltaProcessorTests {
    @Test("finalize hands over everything received at once, for every caller")
    func finalizeDeliversWithoutWaitingForTheReveal() async {
        let restore = Self.setSmoothStreaming(true)
        defer { restore() }

        let text = String(repeating: "The photo shows a city. ", count: 200)
        let turn = ChatTurn(role: .assistant, content: "")
        let processor = StreamingDeltaProcessor(turn: turn)
        processor.receiveDelta("Opening. ")
        processor.receiveDelta(text)
        // The engine-completion relay and the stream consumer both finalize.
        async let first: Void = processor.finalize()
        async let second: Void = processor.finalize()
        _ = await (first, second)
        #expect(turn.content == "Opening. " + text)
        #expect(processor.deliveryTimer == nil)
    }

    @Test("the first token shows at once and later ones share a steady beat")
    func deliveryKeepsASteadyBeat() async {
        let restore = Self.setSmoothStreaming(true)
        defer { restore() }

        for reasoning in [false, true] {
            let turn = ChatTurn(role: .assistant, content: "")
            var syncs = 0
            let processor = StreamingDeltaProcessor(turn: turn) { syncs += 1 }
            let send: (String) -> Void = { reasoning ? processor.receiveReasoning($0) : processor.receiveDelta($0) }
            send("First ")
            #expect(syncs == 1, "time to first token must not wait for a beat")
            for n in 0 ..< 50 { send("word\(n) ") }
            #expect(syncs == 1, "a burst waits for the next beat")
            try? await Task.sleep(for: .seconds(StreamingDeltaProcessor.deliveryInterval))
            processor.deliveryTimer?.fire()
            #expect(syncs == 2, "and lands as one update")
            let received = reasoning ? turn.thinking : turn.content
            #expect(received.hasSuffix("word49 "))
            processor.deliveryTimer?.fire()
            #expect(processor.deliveryTimer == nil, "a stalled stream leaves no timer running")
            await processor.finalize()
        }
    }

    private static func setSmoothStreaming(_ enabled: Bool) -> () -> Void {
        let key = "chatSmoothStreamingEnabled"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(enabled, forKey: key)
        return {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    @Test("requested repetitions survive both delivery modes and chunk boundaries")
    func repeatedDataIsDeliveredWithoutIntervention() async {
        let key = "chatSmoothStreamingEnabled"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let line = "The north gate remains open.\n"
        let payloads = [
            String(repeating: line, count: 20),
            String(repeating: "> " + line, count: 20),
            "~~~text\n" + String(repeating: line, count: 20) + "~~~",
            "```text\n" + String(repeating: line, count: 20) + "```",
            "| Status |\n| --- |\n" + String(repeating: "| unchanged |\n", count: 20),
        ]
        for smooth in [false, true] {
            UserDefaults.standard.set(smooth, forKey: key)
            for text in payloads {
                for characterChunks in [false, true] {
                    let turn = ChatTurn(role: .assistant, content: "")
                    let processor = StreamingDeltaProcessor(turn: turn)
                    let reasoning = String(repeating: "Checking the fixture.\n", count: 20)
                    processor.receiveReasoning(reasoning)
                    if characterChunks {
                        for character in text { processor.receiveDelta(String(character)) }
                    } else {
                        processor.receiveDelta(text)
                    }
                    await processor.finalize()
                    #expect(turn.content == text, "preserve every repeated line and fence")
                    #expect(turn.thinking == reasoning, "keep reasoning on its own channel")
                    #expect(processor.deliveryTimer == nil)
                }
            }
        }
    }

    @Test("reset leaves the next turn untouched by text the last one had pending")
    func resetDropsPendingText() async {
        let restore = Self.setSmoothStreaming(true)
        defer { restore() }
        let processor = StreamingDeltaProcessor(turn: ChatTurn(role: .assistant, content: ""))
        processor.receiveDelta("first ")
        processor.receiveDelta(String(repeating: "tail ", count: 200))
        let nextTurn = ChatTurn(role: .assistant, content: "")
        processor.reset(turn: nextTurn)
        #expect(processor.deliveryTimer == nil)
        await processor.finalize()
        #expect(nextTurn.contentIsEmpty)
    }

    @Test("deallocating mid-stream invalidates the live delivery timer")
    func deallocMidStreamInvalidatesDeliveryTimer() async {
        let key = "chatSmoothStreamingEnabled"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let turn = ChatTurn(role: .assistant, content: "")
        var processor: StreamingDeltaProcessor? = StreamingDeltaProcessor(turn: turn)
        weak var weakProcessor = processor

        // A pending buffer starts the repeating delivery timer.
        processor?.receiveDelta(String(repeating: "x", count: 500))
        let timer = processor?.deliveryTimer
        #expect(timer?.isValid == true)

        // Simulate the chat window/session going away mid-stream: the
        // processor deallocates while the delivery timer is still scheduled. The run loop keeps the Timer object
        // alive, so without a deinit invalidation it would tick forever,
        // doing nothing for the rest of the process.
        processor = nil
        await Task.yield()

        #expect(weakProcessor == nil)
        #expect(timer?.isValid == false)
    }
}
