//
//  GenerationEventMapperTests.swift
//  osaurusTests
//
//  Tests for `GenerationEventMapper` — translates vmlx-swift-lm `Generation`
//  events into osaurus `ModelRuntimeEvent`. Tool-call parsing, reasoning
//  extraction, and text-level stop matching are all owned by vmlx; these
//  tests only exercise the bridge.
//

import Foundation
import MLXLMCommon
import Testing

@testable import OsaurusCore

@Suite("GenerationEventMapper bridge behaviour")
struct GenerationEventMapperTests {
    @Test(.timeLimit(.minutes(1)))
    func reportsFailureOnceWithoutChangingTheErrorOrAbandoningProducerDrain() async {
        let failure = GenerationFailure(stage: .decoding,
            cause: "kIOGPUCommandBufferCallbackErrorImpactingInteractivity: original caller diagnostic")
        let info = GenerateCompletionInfo(promptTokenCount: 72, generationTokenCount: 11,
            promptTime: 0, generationTime: 0, stopReason: .cancelled, generationFailure: failure)
        let source = MapperDuplicateFailureSource(info: info)
        let recorder = MapperFailureRecorder()
        let events = AsyncStream<Generation>(unfolding: { await source.next() })
        do {
            for try await event in GenerationEventMapper.map(events: events, modelName: "public--model",
                reportFailure: { recorder.record($0, model: $1, prompt: $2, generated: $3, context: $4) })
            {
                if case .completionInfo = event { Issue.record("Failed generation must not complete successfully") }
            }
            Issue.record("Expected originating error")
        } catch let caught as GenerationFailure {
            #expect(caught == failure)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        await source.drained.wait()
        let reports = recorder.snapshot()
        #expect(reports.count == 1)
        #expect(reports.first?.failure == failure)
        #expect(reports.first?.model == "public--model")
        #expect(reports.first?.prompt == 72)
        #expect(reports.first?.generated == 11)
    }

    /// Preparation failures must retain observed stage/restore figures and
    /// the caller's resolved decode path. Missing or scrubbed counts are not
    /// evidence of zero work.
    @Test(.timeLimit(.minutes(1)))
    func preparationFailureReportCarriesPrefillRestoreAndDecodePathContext() async {
        let failure = GenerationFailure(stage: .preparation,
            cause: "[METAL] Command buffer execution failed: Impacting Interactivity (0000000e:kIOGPUCommandBufferCallbackErrorImpactingInteractivity)")
        // The runtime reports -1 prompt tokens for a preparation failure.
        let info = GenerateCompletionInfo(promptTokenCount: -1, generationTokenCount: -1,
            promptTime: 0, generationTime: 0, stopReason: .cancelled, generationFailure: failure)
        let events: [Generation] = [
            .prefillProgress(PrefillProgress(stage: .cacheLookup, completedUnitCount: 0, totalUnitCount: 4096, detail: "native-mtp")),
            .prefillProgress(PrefillProgress(stage: .cacheRestore, completedUnitCount: 1200, totalUnitCount: 4096, detail: "disk")),
            .prefillProgress(PrefillProgress(stage: .prefill, completedUnitCount: 1712, totalUnitCount: 4096, detail: "running")),
            .info(info),
        ]
        let recorder = MapperFailureRecorder()
        let context = GenerationEventMapper.FailureRequestContext(
            decodePath: "native_mtp:d3", configuredDepth: 3, modelVolumeKind: "external",
            diskRestoreSample: { (bytes: 734_003_200, ms: 2_481.6) })
        do {
            for try await _ in GenerationEventMapper.map(
                events: makeStream(events), modelName: "public--model", promptTokenCount: 4096,
                failureRequestContext: context,
                reportFailure: { recorder.record($0, model: $1, prompt: $2, generated: $3, context: $4) })
            {}
            Issue.record("Expected originating preparation failure")
        } catch let caught as GenerationFailure {
            #expect(caught == failure)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        let reports = recorder.snapshot()
        #expect(reports.count == 1)
        let reported = reports.first?.context
        #expect(reported?.decodePath == "native_mtp:d3")
        #expect(reported?.configuredDepth == 3)
        #expect(reported?.modelVolumeKind == "external")
        #expect(reported?.lastPrefillStage == "prefill")
        #expect(reported?.prefillCompletedUnits == 1712)
        #expect(reported?.prefillTotalUnits == 4096)
        #expect(reported?.restoredTokens == 1200)
        #expect(reported?.restoreDetail == "disk")
        #expect((reported?.cacheRestoreMs ?? -1) >= 0)
        #expect(reported?.diskRestoreBytes == 734_003_200)
        #expect(reported?.diskRestoreMs == 2482)
        #expect(reported?.promptTokens == 4096)

        // The report then fills prompt_tokens from the request, since the
        // runtime's -1 said nothing.
        let report = HandledGPUFailureReport(
            failure: failure, modelName: "public--model", promptTokens: reports.first?.prompt ?? -1,
            generatedTokens: reports.first?.generated ?? -1, context: reported ?? HandledGPUFailureContext())
        #expect(report?.context["prompt_tokens"] as? Int == 4096)
        #expect(report?.context["generated_tokens"] == nil)
        #expect(report?.context["decode_path"] as? String == "native_mtp:d3")
        #expect(report?.context["restored_tokens"] as? Int == 1200)
    }

    /// A request that never reached the cache lookup says nothing about a
    /// restore; one whose lookup missed says it restored 0.
    @Test func failureContextDoesNotInventARestore() async {
        let failure = GenerationFailure(stage: .preparation, cause: "fixture")
        let info = GenerateCompletionInfo(promptTokenCount: -1, generationTokenCount: -1,
            promptTime: 0, generationTime: 0, stopReason: .cancelled, generationFailure: failure)
        let recorder = MapperFailureRecorder()
        do {
            for try await _ in GenerationEventMapper.map(
                events: makeStream([.info(info)]), modelName: "public--model",
                reportFailure: { recorder.record($0, model: $1, prompt: $2, generated: $3, context: $4) })
            {}
        } catch {}
        let before = recorder.snapshot().first?.context
        #expect(before?.restoredTokens == nil)
        #expect(before?.cacheRestoreMs == nil)
        #expect(before?.lastPrefillStage == nil)
        #expect(before?.promptTokens == nil)
        #expect(before?.decodePath == nil)

        let missed = MapperFailureRecorder()
        do {
            for try await _ in GenerationEventMapper.map(
                events: makeStream([
                    .prefillProgress(PrefillProgress(stage: .cacheLookup, completedUnitCount: 0, totalUnitCount: 64)),
                    .prefillProgress(PrefillProgress(stage: .prefill, completedUnitCount: 0, totalUnitCount: 64)),
                    .info(info),
                ]), modelName: "public--model",
                reportFailure: { missed.record($0, model: $1, prompt: $2, generated: $3, context: $4) })
            {}
        } catch {}
        let after = missed.snapshot().first?.context
        #expect(after?.restoredTokens == 0)
        #expect(after?.restoreDetail == nil)
        #expect(after?.cacheRestoreMs == nil)
        #expect(after?.lastPrefillStage == "prefill")
        #expect(after?.prefillTotalUnits == 64)
    }

    @Test func failureDuringCacheLookupDoesNotClaimAColdMiss() async {
        let failure = GenerationFailure(stage: .preparation, cause: "fixture restore failed before a result")
        let info = GenerateCompletionInfo(promptTokenCount: -1, generationTokenCount: -1,
            promptTime: 0, generationTime: 0, stopReason: .cancelled, generationFailure: failure)
        let recorder = MapperFailureRecorder()
        do {
            for try await event in GenerationEventMapper.map(
                events: makeStream([
                    .prefillProgress(PrefillProgress(stage: .cacheLookup, completedUnitCount: 0,
                                                    totalUnitCount: 65536, detail: "native-mtp")),
                    .info(info),
                ]), modelName: "public--model", promptTokenCount: 65536,
                suppressProgressUI: true, recordMTPLastRun: false,
                reportFailure: { recorder.record($0, model: $1, prompt: $2, generated: $3, context: $4) })
            {
                if case .completionInfo = event { Issue.record("Failure must not become a successful completion") }
            }
            Issue.record("Expected the originating preparation failure")
        } catch let caught as GenerationFailure {
            #expect(caught == failure)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        let reports = recorder.snapshot()
        #expect(reports.count == 1)
        let context = reports.first?.context
        #expect(context?.lastPrefillStage == "cacheLookup")
        #expect(context?.lastPrefillOperation == "native-mtp")
        #expect(context?.prefillCompletedUnits == 0)
        #expect(context?.prefillTotalUnits == 65536)
        #expect(context?.promptTokens == 65536)
        #expect(context?.restoredTokens == nil)
        #expect(context?.restoreDetail == nil)
        #expect(context?.cacheRestoreMs == nil)
        #expect(context?.diskRestoreBytes == nil)
        #expect(context?.diskRestoreMs == nil)
    }

    @Test(arguments: ["native-mtp-head-prime", "native-mtp-seed", "native-mtp-bridge", "native-mtp-initial-drafts",
                      "disk", "/Users/private-user/secret-model", "arbitrary user description"])
    func failurePreservesOnlyKnownRuntimeOperationLabels(_ operation: String) async {
        let failure = GenerationFailure(stage: .preparation, cause: "fixture phase boundary failure")
        let info = GenerateCompletionInfo(promptTokenCount: -1, generationTokenCount: -1,
            promptTime: 0, generationTime: 0, stopReason: .cancelled, generationFailure: failure)
        let recorder = MapperFailureRecorder()
        do {
            for try await _ in GenerationEventMapper.map(
                events: makeStream([
                    .prefillProgress(PrefillProgress(stage: .prefill, completedUnitCount: 32,
                                                    totalUnitCount: 64, detail: operation)),
                    .info(info),
                ]), modelName: "public--model", promptTokenCount: 64,
                suppressProgressUI: true, recordMTPLastRun: false,
                reportFailure: { recorder.record($0, model: $1, prompt: $2, generated: $3, context: $4) })
            {}
            Issue.record("Expected the originating preparation failure")
        } catch let caught as GenerationFailure {
            #expect(caught == failure)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        let reports = recorder.snapshot()
        #expect(reports.count == 1)
        let context = reports.first?.context
        let known = ["native-mtp-head-prime", "native-mtp-seed", "native-mtp-bridge", "native-mtp-initial-drafts", "disk"]
        #expect(context?.lastPrefillOperation == (known.contains(operation) ? operation : nil))
        #expect(context?.lastPrefillStage == "prefill")
        #expect(context?.prefillCompletedUnits == 32)
        #expect(context?.prefillTotalUnits == 64)
        #expect(context?.restoredTokens == nil, "A nonzero progress tick alone does not quantify restored state")
    }

    @Test func preparationFailureReachesCallerWithoutCompletion() async {
        let failure = GenerationFailure(stage: .preparation, cause: "fixture projection shape mismatch")
        let info = GenerateCompletionInfo(promptTokenCount: 8, generationTokenCount: 0,
            promptTime: 0, generationTime: 0, stopReason: .cancelled,
            generationFailure: failure)
        var completed = false
        do {
            for try await event in GenerationEventMapper.map(events: makeStream([.info(info)])) {
                if case .completionInfo = event { completed = true }
            }
            Issue.record("Expected originating preparation failure")
        } catch let caught as GenerationFailure {
            #expect(caught == failure)
            #expect(caught.localizedDescription == failure.cause)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(!completed)
    }

    @Test func explicitCancellationRemainsCompletionWithoutFailure() async throws {
        let info = GenerateCompletionInfo(promptTokenCount: 8, generationTokenCount: 0,
            promptTime: 0, generationTime: 0, stopReason: .cancelled)
        let events = try await collect(events: [.info(info)])
        // Terminal stats publish the authoritative prompt count before completion,
        // including for an explicit cancellation with no generated tokens.
        #expect(info.generationFailure == nil)
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        guard case .inputTokenCount(let promptTokens) = events[0] else {
            Issue.record("Expected authoritative input token count first")
            return
        }
        #expect(promptTokens == 8)
        guard case .completionInfo(let tokens, _, let unclosedReasoning, let reason, _, let mtp) = events[1]
        else {
            Issue.record("Expected cancellation completion second")
            return
        }
        #expect(tokens == 0)
        #expect(!unclosedReasoning)
        #expect(reason == "cancelled")
        #expect(mtp == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func preparationFailureFinishesSurfaceWhileProducerDrainStaysOwned() async {
        let failure = GenerationFailure(stage: .preparation, cause: "fixture pending cleanup")
        let source = MapperDelayedFailureSource(failure: failure)
        let cancellation = MapperCancellationProbe()
        let upstream = AsyncStream<Generation>(unfolding: {
            await source.next()
        }, onCancel: {
            cancellation.markCancellation()
        })
        let mapped = GenerationEventMapper.map(
            events: upstream,
            onConsumerCancellation: { cancellation.markCancellation() }
        )
        let consumer = Task { () -> GenerationFailure? in
            do {
                for try await event in mapped {
                    if case .completionInfo = event {
                        Issue.record("A preparation failure must not emit successful completion")
                    }
                }
                Issue.record("Expected originating preparation failure")
                return nil
            } catch let error as GenerationFailure {
                return error
            } catch {
                Issue.record("Unexpected error: \(error)")
                return nil
            }
        }
        await withTaskCancellationHandler {
            #expect(await consumer.value == failure)
            // next() signals this only after the mapper asks for the event AFTER
            // terminal failure. Cleanup cannot finish until the test opens its gate.
            await source.drainEntered.wait()
            #expect(!cancellation.sawCancellation)
            await source.releaseDrain.signal()
            await source.drainFinished.wait()
            #expect(!cancellation.sawCancellation)
        } onCancel: {
            // A failed watchdog must not strand the deliberately held producer.
            consumer.cancel()
            Task {
                await source.releaseDrain.signal()
                await source.drainEntered.signal()
                await source.drainFinished.signal()
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingLiveConsumerIsNotPreparationFailure() async {
        let (upstream, producer) = AsyncStream<Generation>.makeStream()
        defer { producer.finish() }
        let firstOutput = MapperAsyncLatch()
        let cancellation = MapperCancellationProbe()
        let mapped = GenerationEventMapper.map(
            events: upstream,
            onConsumerCancellation: { cancellation.markCancellation() }
        )
        let consumer = Task {
            do {
                for try await event in mapped {
                    if case .tokens("started") = event { await firstOutput.signal() }
                }
            } catch is CancellationError {
                // An explicitly cancelled consumer may terminate or throw this
                // standard task error; neither is a preparation failure.
            } catch {
                Issue.record("Consumer cancellation became runtime failure: \(error)")
            }
        }
        producer.yield(.chunk("started"))
        await withTaskCancellationHandler {
            await firstOutput.wait()
            consumer.cancel()
            await consumer.value
            #expect(cancellation.sawCancellation)
        } onCancel: {
            consumer.cancel()
            producer.finish()
            Task { await firstOutput.signal() }
        }
    }

    @Test func cancellationLikeDiagnosticStillPreservesTypedPreparationFailure() async {
        // Error text is not authority to reclassify a reported runtime failure
        // as an explicit user cancellation.
        let failure = GenerationFailure(
            stage: .preparation, cause: CancellationError().localizedDescription)
        let info = GenerateCompletionInfo(
            promptTokenCount: 1, generationTokenCount: 0, promptTime: 0,
            generationTime: 0, stopReason: .cancelled, generationFailure: failure)
        do {
            for try await _ in GenerationEventMapper.map(events: makeStream([.info(info)])) {}
            Issue.record("Expected typed preparation failure")
        } catch let error as GenerationFailure {
            #expect(error == failure)
        } catch {
            Issue.record("Originating failure was reclassified: \(error)")
        }
    }

    @Test func nativeXMLOrderSurvivesAppJSONHistory() async throws {
        let call = MLXLMCommon.ToolCall(function: .init(
            name: "write", arguments: ["path": .string("note.md"), "content": .string("007")],
            argumentOrder: ["path", "content"]))
        let out = try await collect(events: [.toolCall(call)])
        guard case .toolInvocation(_, let json) = out.first else {
            Issue.record("Missing tool invocation"); return
        }
        #expect(json == #"{"path":"note.md","content":"007"}"#)
        let arguments = try JSONDecoder().decode([String: MLXLMCommon.JSONValue].self, from: Data(json.utf8))
        let restored = MLXLMCommon.ToolCall.Function(name: "write", arguments: arguments, rawArgumentsJSON: json)
        #expect(restored.argumentOrder == ["path", "content"])
        #expect(restored.arguments == call.function.arguments)
    }

    @Test(arguments: [["path"], ["path", "path"], ["missing", "content"]])
    func invalidXMLOrderKeepsAllArguments(_ order: [String]) async throws {
        let call = MLXLMCommon.ToolCall(function: .init(
            name: "write", arguments: ["path": .string("note.md"), "content": .string("007")],
            argumentOrder: order))
        let out = try await collect(events: [.toolCall(call)])
        guard case .toolInvocation(_, let json) = out.first else {
            Issue.record("Missing tool invocation"); return
        }
        #expect(json == #"{"content":"007","path":"note.md"}"#)
    }

    @Test func xmlFunctionParserOrderSurvivesChatEngineAndHistoryMapping() async throws {
        let parser = XMLFunctionParser(startTag: "<tool_call>", endTag: "</tool_call>")
        let parsed = try #require(
            parser.parse(
                content: """
                <function=agent_action>
                <parameter=verb>click</parameter>
                <parameter=target>{"mark": 4}</parameter>
                <parameter=note>Archive</parameter>
                </function>
                """,
                tools: nil
            )
        )
        #expect(parsed.function.argumentOrder == ["verb", "target", "note"])

        let events = try await collect(events: [.toolCall(parsed)])
        guard case .toolInvocation(_, let mapperJSON) = events.first else {
            Issue.record("Missing tool invocation")
            return
        }
        // Survives ChatEngine's argument normalization + coercion without re-sorting keys.
        let storedJSON = ChatEngine.canonicalToolArgumentsJSON(
            mapperJSON,
            schema: AgentAction.schema
        )
        let verbIdx = try #require(storedJSON.range(of: #""verb""#)?.lowerBound)
        let targetIdx = try #require(storedJSON.range(of: #""target""#)?.lowerBound)
        let noteIdx = try #require(storedJSON.range(of: #""note""#)?.lowerBound)
        #expect(verbIdx < targetIdx)
        #expect(targetIdx < noteIdx)

        // Survives stored ChatMessage -> ModelRuntime.makeMLXChatMessages -> vMLX argumentOrder.
        let assistant = ChatMessage(
            role: "assistant",
            content: nil,
            tool_calls: [
                ToolCall(
                    id: "call_1",
                    type: "function",
                    function: ToolCallFunction(name: AgentAction.toolName, arguments: storedJSON)
                )
            ],
            tool_call_id: nil
        )
        let mlxMessages = try ModelRuntime.makeMLXChatMessages(
            [assistant],
            preserveStructuredToolHistory: true
        )
        let restoredCall = try #require(mlxMessages.first?.toolCalls?.first)
        #expect(restoredCall.function.argumentOrder == ["verb", "target", "note"])
    }

    private final class TerminationProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?

        func record(_ termination: AsyncThrowingStream<ModelRuntimeEvent, Error>.Continuation.Termination) {
            lock.lock()
            value = switch termination {
            case .cancelled: "cancelled"
            case .finished: "finished"
            @unknown default: "unknown"
            }
            lock.unlock()
        }

        func snapshot() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private func makeStream(_ events: [Generation]) -> AsyncStream<Generation> {
        AsyncStream { continuation in
            for ev in events { continuation.yield(ev) }
            continuation.finish()
        }
    }

    private func collect(
        events: [Generation],
        modelName: String = ""
    ) async throws -> [ModelRuntimeEvent] {
        let stream = makeStream(events)
        let mapped = GenerationEventMapper.map(events: stream, modelName: modelName)
        var out: [ModelRuntimeEvent] = []
        for try await ev in mapped { out.append(ev) }
        return out
    }

    @Test func toolBridge_dispatchesAtLogicalCompletionAndDrainsUpstream() async throws {
        let probe = TerminationProbe()
        let (upstream, upstreamContinuation) =
            AsyncThrowingStream<ModelRuntimeEvent, Error>.makeStream()
        upstreamContinuation.onTermination = { termination in
            probe.record(termination)
        }

        let bridged = ModelRuntime.bridgeToolEventStream(upstream)
        let consumer = Task { () -> String in
            do {
                for try await _ in bridged {}
                return "missing"
            } catch let invocation as ServiceToolInvocation {
                return invocation.toolName
            } catch {
                return "wrong-error"
            }
        }

        upstreamContinuation.yield(
            .toolInvocation(name: "read_file", argsJSON: #"{"path":"a.txt"}"#)
        )
        upstreamContinuation.yield(
            .completionInfo(
                tokenCount: 4,
                tokensPerSecond: 100,
                unclosedReasoning: false,
                stopReason: "tool_calls",
                promptTokensPerSecond: 1_000,
                mtp: nil
            )
        )
        #expect(await consumer.value == "read_file")
        // Logical completion dispatches without waiting for wrapper EOF and
        // must not cancel the cache-owning tail. A first closed envelope alone
        // cannot safely dispatch: another call may follow it before completion.
        #expect(probe.snapshot() == nil)
        upstreamContinuation.finish()

        for _ in 0 ..< 100 where probe.snapshot() == nil {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(probe.snapshot() == "finished")
    }

    @Test func chunk_passes_through_as_tokens() async throws {
        let events: [Generation] = [
            .chunk("Hello, "),
            .chunk("world!"),
        ]
        let out = try await collect(events: events)
        var assembled = ""
        for ev in out {
            if case .tokens(let s) = ev { assembled += s }
        }
        #expect(assembled == "Hello, world!")
    }

    @Test func nativeBridgeKeepsTheMappedEngineBatch() async throws {
        let calls = ["east", "west"].map { zone in
            MLXLMCommon.ToolCall(function: .init(name: "lookup_zone", arguments: ["zone": .string(zone)]))
        }
        let mapped = GenerationEventMapper.map(events: makeStream([
            .toolCall(calls[0]), .toolCall(calls[1]),
            .info(GenerateCompletionInfo(promptTokenCount: 64, generationTokenCount: 42,
                                         promptTime: 0.25, generationTime: 2, stopReason: .stop)),
        ]))
        do {
            for try await _ in ModelRuntime.bridgeToolEventStream(mapped) {}
            Issue.record("Expected the full native batch")
        } catch let batch as ServiceToolInvocations {
            #expect(batch.invocations.map(\.toolName) == ["lookup_zone", "lookup_zone"])
            #expect(batch.invocations.map(\.jsonArguments) == [#"{"zone":"east"}"#, #"{"zone":"west"}"#])
        }
    }

    @Test func toolCall_emits_serialized_arguments() async throws {
        // ToolCall.Function only exposes
        //   `init(name:, arguments: [String: any Sendable])`
        // which internally maps each value through `JSONValue.from(_:)`.
        // Pass primitive Sendable values so the conversion picks the
        // matching JSONValue case (string/int/...).
        let args: [String: any Sendable] = [
            "q": "hi",
            "n": 3,
        ]
        let call = MLXLMCommon.ToolCall(
            function: MLXLMCommon.ToolCall.Function(
                name: "lookup",
                arguments: args
            )
        )
        let events: [Generation] = [.toolCall(call)]
        let out = try await collect(events: events)
        guard case .toolInvocation(let name, let argsJSON) = out.first else {
            Issue.record("expected toolInvocation, got \(String(describing: out.first))")
            return
        }
        #expect(name == "lookup")
        // JSON is unordered; assert by parsing back.
        let parsed = try JSONSerialization.jsonObject(with: Data(argsJSON.utf8)) as? [String: Any]
        #expect(parsed?["q"] as? String == "hi")
        #expect((parsed?["n"] as? Int) == 3 || (parsed?["n"] as? Double) == 3.0)
    }

    @Test func toolCallProgress_passes_through_with_committed_call() async throws {
        // While the engine buffers a tool-call envelope it now streams
        // `.toolCallProgress` deltas (raw envelope text), then the committed
        // `.toolCall` once it closes. The bridge must forward each progress
        // delta as `.toolCallProgress` AND still surface the final call as
        // `.toolInvocation` — the progress event never replaces the call.
        let args: [String: any Sendable] = ["path": "/tmp/a.txt"]
        let call = MLXLMCommon.ToolCall(
            function: MLXLMCommon.ToolCall.Function(
                name: "write_file",
                arguments: args
            )
        )
        let events: [Generation] = [
            .toolCallProgress("<tool_call>{\"name\": \"write_"),
            .toolCallProgress("file\", \"arguments\": {\"path\":"),
            .toolCallProgress(" \"/tmp/a.txt\"}}"),
            .toolCall(call),
        ]
        let out = try await collect(events: events)

        let progressDeltas = out.compactMap { ev -> String? in
            if case .toolCallProgress(let s) = ev { return s } else { return nil }
        }
        #expect(progressDeltas.count == 3)
        #expect(progressDeltas.joined().contains("write_file"))

        #expect(
            out.contains { if case .toolInvocation(let n, _) = $0 { n == "write_file" } else { false } }
        )
    }

    @Test func toolCall_preserves_valid_native_argument_order() async throws {
        let call = MLXLMCommon.ToolCall(
            function: MLXLMCommon.ToolCall.Function(
                name: "ordered",
                arguments: [
                    "zeta": .int(7),
                    "alpha": .string("ready"),
                ],
                rawArgumentsJSON: "{\"zeta\": 7, \"alpha\": \"ready\"}"
            )
        )
        let out = try await collect(events: [.toolCall(call)])
        guard case .toolInvocation(_, let argsJSON) = out.first else {
            Issue.record("expected toolInvocation")
            return
        }
        #expect(argsJSON == "{\"zeta\": 7, \"alpha\": \"ready\"}")
    }

    @Test func toolCall_rejects_mismatched_raw_argument_text() async throws {
        let call = MLXLMCommon.ToolCall(
            function: MLXLMCommon.ToolCall.Function(
                name: "ordered",
                arguments: ["count": .int(2)],
                rawArgumentsJSON: "{\"count\": 999}"
            )
        )
        let out = try await collect(events: [.toolCall(call)])
        guard case .toolInvocation(_, let argsJSON) = out.first else {
            Issue.record("expected toolInvocation")
            return
        }
        let decoded = try JSONDecoder().decode(
            [String: MLXLMCommon.JSONValue].self,
            from: Data(argsJSON.utf8)
        )
        #expect(decoded == ["count": .int(2)])
        #expect(argsJSON != "{\"count\": 999}")
    }

    @Test func toolCallProgress_drops_empty_deltas() async throws {
        // Empty envelope deltas carry no preview and must not produce events.
        let events: [Generation] = [.toolCallProgress("")]
        let out = try await collect(events: events)
        #expect(!out.contains { if case .toolCallProgress = $0 { true } else { false } })
    }

    @Test func info_emits_completionInfo() async throws {
        let info = GenerateCompletionInfo(
            promptTokenCount: 12,
            generationTokenCount: 8,
            promptTime: 0.1,
            generationTime: 0.2
        )
        let events: [Generation] = [.chunk("ok"), .info(info)]
        let out = try await collect(events: events)
        guard case .completionInfo(let count, let tps, let unclosed, let stopReason, _, _) = out.last else {
            Issue.record("expected completionInfo at end, got \(String(describing: out.last))")
            return
        }
        #expect(count == 8)
        #expect(tps > 0)
        // Default-constructed GenerateCompletionInfo carries unclosedReasoning=false;
        // a healthy stream that emitted </think> properly should mirror that here.
        #expect(unclosed == false)
        #expect(stopReason == "stop")
    }

    @Test func info_propagates_unclosedReasoning_when_trapped() async throws {
        let info = GenerateCompletionInfo(
            promptTokenCount: 11,
            generationTokenCount: 1024,
            promptTime: 0.1,
            generationTime: 90.0,
            stopReason: .length,
            unclosedReasoning: true
        )
        let events: [Generation] = [.reasoning("Self-Correction…"), .info(info)]
        let out = try await collect(events: events)
        guard case .completionInfo(_, _, let unclosed, let stopReason, _, _) = out.last else {
            Issue.record("expected completionInfo at end, got \(String(describing: out.last))")
            return
        }
        #expect(
            unclosed == true,
            "vmlx flagged trapped-thinking; mapper must surface it on the runtime event."
        )
        #expect(stopReason == "length")
    }

    @Test func info_propagates_unclosedReasoning_for_minimax_thinkingRail() async throws {
        let info = GenerateCompletionInfo(
            promptTokenCount: 11,
            generationTokenCount: 32,
            promptTime: 0.1,
            generationTime: 2.0,
            stopReason: .stop,
            unclosedReasoning: true
        )
        let out = try await collect(
            events: [.reasoning("The user is straightforward greeting"), .info(info)],
            modelName: "JANGQ-AI/MiniMax-M2.7-JANGTQ"
        )
        guard case .completionInfo(_, _, let unclosed, _, _, _) = out.last else {
            Issue.record("expected completionInfo at end, got \(String(describing: out.last))")
            return
        }
        #expect(
            unclosed == true,
            "MiniMax thinking-on output must preserve trapped-thinking diagnostics on the reasoning rail."
        )
    }

    @Test func empty_chunks_are_ignored() async throws {
        let events: [Generation] = [.chunk(""), .chunk("text"), .chunk("")]
        let out = try await collect(events: events)
        let texts: [String] = out.compactMap {
            if case .tokens(let s) = $0 { return s } else { return nil }
        }
        #expect(texts == ["text"])
    }

    @Test func reasoning_event_emits_reasoning_runtime_event() async throws {
        // vmlx-swift-lm's BatchEngine emits `Generation.reasoning(String)`
        // deltas on a separate channel from `.chunk`. The mapper must
        // forward each one as `ModelRuntimeEvent.reasoning` while keeping
        // chunk tokens on the `.tokens` channel.
        let events: [Generation] = [
            .reasoning("alpha"),
            .reasoning("beta"),
            .chunk("answer"),
        ]
        let out = try await collect(events: events)

        var reasoningPieces: [String] = []
        var tokenPieces: [String] = []
        for ev in out {
            switch ev {
            case .reasoning(let s): reasoningPieces.append(s)
            case .tokens(let s): tokenPieces.append(s)
            default: continue
            }
        }
        #expect(reasoningPieces == ["alpha", "beta"])
        #expect(tokenPieces == ["answer"])
    }

    @Test func prefillProgress_emits_runtime_progress_event() async throws {
        let events: [Generation] = [
            .prefillProgress(
                PrefillProgress(
                    stage: .cacheRestore,
                    completedUnitCount: 512,
                    totalUnitCount: 2048,
                    detail: "disk L2"
                )
            ),
            .prefillProgress(
                PrefillProgress(
                    stage: .prefill,
                    completedUnitCount: 1024,
                    totalUnitCount: 2048,
                    detail: "model.prepare"
                )
            ),
            .chunk("answer"),
        ]
        let out = try await collect(events: events)
        let progress = out.compactMap {
            if case .prefillProgress(let state) = $0 { state } else { nil }
        }
        #expect(progress.count == 2)
        #expect(progress[0].stage == .cacheRestore)
        #expect(progress[0].completedUnitCount == 512)
        #expect(progress[0].totalUnitCount == 2048)
        #expect(progress[0].detail == "disk L2")
        #expect(progress[1].stage == .prefill)
        #expect(progress[1].percentCompleted == 50)
    }

    @Test func empty_reasoning_is_skipped() async throws {
        let events: [Generation] = [
            .reasoning(""),
            .reasoning("kept"),
            .reasoning(""),
        ]
        let out = try await collect(events: events)
        let reasoning: [String] = out.compactMap {
            if case .reasoning(let s) = $0 { return s } else { return nil }
        }
        #expect(reasoning == ["kept"])
    }

    /// Ling/Bailing uses the same typed reasoning channel as other local
    /// reasoning-capable families. If a no-thinking prompt still emits
    /// `.reasoning`, that is a runtime/template/parser row to root-cause, not
    /// something Osaurus should hide by merging reasoning into visible content.
    @Test func reasoning_stays_separate_for_ling_family() async throws {
        let events: [Generation] = [
            .chunk("Hi! "),
            .reasoning("(silent thinking that would otherwise hang the UI)"),
            .chunk(" 7×6=42."),
        ]
        for modelName in [
            "OsaurusAI/Ling-2.6-flash-MXFP4",
            "ling-2.6-flash-mxfp4",
            "JANGQ-AI/Ling-2.6-flash-JANGTQ2-CRACK",
        ] {
            let out = try await collect(events: events, modelName: modelName)
            #expect(
                out.contains(where: { if case .reasoning = $0 { true } else { false } }),
                "Ling reasoning must stay on the reasoning rail for root-cause visibility: \(modelName)"
            )
            let assembled = out.compactMap {
                if case .tokens(let s) = $0 { s } else { nil }
            }.joined()
            #expect(
                assembled == "Hi!  7×6=42.",
                "Ling visible content must not include hidden reasoning text: \(modelName) — got \(assembled)"
            )
        }
    }

    /// MiniMax M2/M2.7 opens `<think>` directly in the assistant generation
    /// prompt when Thinking is enabled. That output must remain on the
    /// reasoning rail so ChatView renders the Thinking block and can switch to
    /// visible content only after vmlx observes `</think>`.
    @Test func reasoning_stays_separate_for_minimax_family() async throws {
        let events: [Generation] = [
            .reasoning("The user is straightforward greeting. "),
            .reasoning("I should answer briefly."),
        ]
        for modelName in [
            "MiniMax-M2.7-JANGTQ",
            "JANGQ-AI/MiniMax-M2.7-JANGTQ",
            "OsaurusAI/MiniMax-M2.7-JANGTQ4",
            "minimax_m2",
        ] {
            let out = try await collect(events: events, modelName: modelName)
            #expect(
                !out.contains(where: { if case .tokens = $0 { true } else { false } }),
                "MiniMax thinking-on deltas must not be promoted to content before `</think>`: \(modelName)"
            )
            let reasoning = out.compactMap {
                if case .reasoning(let s) = $0 { s } else { nil }
            }.joined()
            #expect(
                reasoning == "The user is straightforward greeting. I should answer briefly.",
                "MiniMax thinking-on deltas must remain renderable in the Thinking block: \(modelName)"
            )
        }
    }

    @Test func missingTerminalInfoPreservesReasoningWithoutInventingCompletionOrUsage() async throws {
        let out = try await collect(
            events: [
                .reasoning("The user is straightforward greeting. "),
                .reasoning("I should answer briefly."),
            ],
            modelName: "JANGQ-AI/MiniMax-M2.7-JANGTQ"
        )
        #expect(out.compactMap { if case .reasoning(let text) = $0 { text } else { nil } }.joined()
            == "The user is straightforward greeting. I should answer briefly.")
        #expect(!out.contains { if case .completionInfo = $0 { true } else { false } })
        let native = ResponsesGenerationStream.native(
            GenerationEventMapper.map(events: makeStream([.reasoning("partial")]))
        )
        var reasoning = ""
        do {
            for try await event in native {
                if case .reasoningDelta(let text) = event { reasoning += text }
                if case .responseCompleted = event { Issue.record("Missing info became a completed response") }
            }
            Issue.record("Missing native completion must fail")
        } catch ResponsesGenerationStream.StreamError.missingCompletion {
            #expect(reasoning == "partial")
        } catch { Issue.record("Unexpected error: \(error)") }
    }

    @Test("consumer cancellation directly cancels the owned runtime generation")
    func consumerCancellationInvokesDirectGenerationCancellation() async {
        let (events, producer) = AsyncStream<Generation>.makeStream()
        let probe = MapperCancellationProbe()
        let mapped = GenerationEventMapper.map(
            events: events,
            modelName: "cancel-owned-generation",
            onConsumerCancellation: {
                probe.markCancellation()
            }
        )

        let consumer = Task {
            do {
                for try await _ in mapped {
                    probe.markEvent()
                }
            } catch {
                // Cancellation is the expected test exit.
            }
        }

        producer.yield(.chunk("started"))
        for _ in 0 ..< 100 where !probe.sawEvent {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(probe.sawEvent)

        consumer.cancel()
        await consumer.value
        for _ in 0 ..< 100 where !probe.sawCancellation {
            try? await Task.sleep(for: .milliseconds(10))
        }
        producer.finish()

        #expect(
            probe.sawCancellation,
            "dropping a cancelled consumer must directly cancel its exact ModelRuntime generation wrapper"
        )
    }

    @Test("terminal info finishes the surface while upstream cleanup remains open")
    func terminalInfoFinishesSurfaceBeforeCleanupDrain() async throws {
        let (events, producer) = AsyncStream<Generation>.makeStream()
        let cancellationProbe = MapperCancellationProbe()
        let mapped = GenerationEventMapper.map(
            events: events,
            modelName: "slow-cache-store",
            onConsumerCancellation: { cancellationProbe.markCancellation() }
        )

        let consumer = Task { () throws -> [ModelRuntimeEvent] in
            var output: [ModelRuntimeEvent] = []
            for try await event in mapped { output.append(event) }
            return output
        }

        producer.yield(.chunk("ready"))
        producer.yield(.info(GenerateCompletionInfo(
            promptTokenCount: 32,
            generationTokenCount: 1,
            promptTime: 0.25,
            generationTime: 0.05,
            stopReason: .stop
        )))

        let output = try await withThrowingTaskGroup(
            of: [ModelRuntimeEvent].self
        ) { group in
            group.addTask { try await consumer.value }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw MapperTestTimeout()
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }

        #expect(output.contains { if case .tokens("ready") = $0 { true } else { false } })
        #expect(output.contains { if case .completionInfo = $0 { true } else { false } })
        #expect(!cancellationProbe.sawCancellation)

        // The user-facing consumer has completed even though the producer is
        // intentionally still open, modelling vmlx's serialized cache drain.
        producer.finish()
    }

    /// ZAYA1 (Zyphra; `model_type=zaya`) is reasoning-capable. Unlike Ling,
    /// its `.reasoning` stream must stay on the reasoning channel so the UI
    /// can render the Thinking panel when the user opts in.
    @Test func reasoning_stays_separate_for_zaya_family() async throws {
        let events: [Generation] = [
            .chunk("Hello! "),
            .reasoning("(zaya hidden reasoning)"),
        ]
        for modelName in [
            "Zyphra/Zaya1-8B-JANGTQ4",
            "zaya1-8b-mxfp4",
            "Zyphra/Zaya-S-7B-Future",
        ] {
            let out = try await collect(events: events, modelName: modelName)
            let assembled = out.compactMap {
                if case .tokens(let s) = $0 { s } else { nil }
            }.joined()
            let reasoning = out.compactMap {
                if case .reasoning(let s) = $0 { s } else { nil }
            }
            #expect(assembled == "Hello! ")
            #expect(reasoning == ["(zaya hidden reasoning)"])
        }
    }

    /// Reasoning-capable families (Qwen3, Nemotron, OpenAI o-series, Auto)
    /// must keep the channel split so the UI can render thinking panels.
    /// ZAYA is included here to guard the corrected policy: it is
    /// reasoning-capable and must not trip the Ling-only merge.
    @Test func reasoning_stays_separate_for_other_families() async throws {
        let events: [Generation] = [
            .chunk("answer "),
            .reasoning("alpha"),
            .reasoning("beta"),
        ]
        for modelName in [
            "OsaurusAI/Qwen3.6-35B-A3B-mxfp4",
            "OsaurusAI/Nemotron-3-Nano-Omni-30B-A3B-MXFP4",
            "Zyphra/Zaya1-8B-JANGTQ4",
            "lmstudio-community/gpt-oss-20b-MLX-8bit",
            "dataset/notminimax_m2",
            "not-minimaxed",
            "dataset/zayasaurus",  // ZAYA boundary regression
            "lazyaardvark",  // ZAYA boundary regression
            "",  // empty — default branch
        ] {
            let out = try await collect(events: events, modelName: modelName)
            let reasoning = out.compactMap {
                if case .reasoning(let s) = $0 { s } else { nil }
            }
            #expect(
                reasoning == ["alpha", "beta"],
                "non-Ling families must keep reasoning channel split: \(modelName)"
            )
        }
    }

    @Test func toolCall_serialization_failure_emits_error_envelope() async throws {
        // `JSONSerialization` rejects non-finite Doubles unless
        // `.fragmentsAllowed` is passed. Feed a `Double.infinity`
        // primitive so `JSONValue.from(_:)` produces `.double(.infinity)`
        // and the mapper's `serializeArguments` hits its error-envelope
        // branch — asserting the structured error reaches the emitted
        // `argsJSON` instead of the silent `{}` fallback we used to ship.
        let args: [String: any Sendable] = [
            "value": Double.infinity
        ]
        let call = MLXLMCommon.ToolCall(
            function: MLXLMCommon.ToolCall.Function(
                name: "broken",
                arguments: args
            )
        )
        let out = try await collect(events: [.toolCall(call)])
        guard case .toolInvocation(let name, let argsJSON) = out.first else {
            Issue.record("expected toolInvocation, got \(String(describing: out.first))")
            return
        }
        #expect(name == "broken")
        #expect(argsJSON.contains("\"_error\":\"argument_serialization_failed\""))
        #expect(argsJSON.contains("\"_tool\":\"broken\""))
    }
}

private struct MapperTestTimeout: Error {}

private final class MapperFailureRecorder: @unchecked Sendable {
    struct Row: Sendable {
        let failure: GenerationFailure
        let model: String
        let prompt: Int
        let generated: Int
        let context: HandledGPUFailureContext
    }
    private let lock = NSLock()
    private var rows: [Row] = []
    func record(
        _ failure: GenerationFailure, model: String, prompt: Int, generated: Int,
        context: HandledGPUFailureContext
    ) {
        lock.lock()
        defer { lock.unlock() }
        rows.append(Row(failure: failure, model: model, prompt: prompt, generated: generated, context: context))
    }
    func snapshot() -> [Row] {
        lock.lock()
        defer { lock.unlock() }
        return rows
    }
}

private actor MapperDuplicateFailureSource {
    let drained = MapperAsyncLatch()
    private let info: GenerateCompletionInfo
    private var reads = 0
    init(info: GenerateCompletionInfo) { self.info = info }
    func next() async -> Generation? {
        reads += 1
        if reads <= 2 { return .info(info) }
        await drained.signal()
        return nil
    }
}

private final class MapperCancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var event = false
    private var cancellation = false

    func markEvent() {
        lock.lock()
        event = true
        lock.unlock()
    }

    func markCancellation() {
        lock.lock()
        cancellation = true
        lock.unlock()
    }

    var sawEvent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return event
    }

    var sawCancellation: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellation
    }
}

/// One-shot async barriers express ownership ordering without timing sleeps.
private actor MapperAsyncLatch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func signal() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor MapperDelayedFailureSource {
    let drainEntered = MapperAsyncLatch()
    let releaseDrain = MapperAsyncLatch()
    let drainFinished = MapperAsyncLatch()
    private let failure: GenerationFailure
    private var sentFailure = false
    init(failure: GenerationFailure) { self.failure = failure }
    func next() async -> Generation? {
        if !sentFailure {
            sentFailure = true
            return .info(GenerateCompletionInfo(
                promptTokenCount: 8, generationTokenCount: 0, promptTime: 0,
                generationTime: 0, stopReason: .cancelled, generationFailure: failure))
        }
        await drainEntered.signal()
        await releaseDrain.wait()
        await drainFinished.signal()
        return nil
    }
}
