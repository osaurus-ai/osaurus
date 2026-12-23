//
//  ResponseWriters.swift
//  osaurus
//
//  Created by Robin on 8/29/25.
//

import Foundation
import IkigaJSON
import NIOCore
import NIOHTTP1

protocol ResponseWriter {
    func writeHeaders(_ context: ChannelHandlerContext, extraHeaders: [(String, String)]?)
    func writeRole(
        _ role: String,
        model: String,
        responseId: String,
        created: Int,
        prefixHash: String?,
        context: ChannelHandlerContext
    )
    func writeContent(
        _ content: String,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    )
    func writeFinish(
        _ model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    )
    /// Emit an error payload over the current streaming format and flush
    func writeError(_ message: String, context: ChannelHandlerContext)
    func writeErrorFromThrown(_ error: Error, context: ChannelHandlerContext)
    func writeStructuredError(message: String, type: String, code: String?, context: ChannelHandlerContext)
    func writeEnd(_ context: ChannelHandlerContext)
}

extension ResponseWriter {
    /// Write a structured error payload, inferring `type` / `code`
    /// from a thrown `Error`. Privacy Filter errors are surfaced
    /// with `type = "privacy_filter"` and a stable `code` (e.g.
    /// `privacy_filter_scrub_leaked`) so API clients can route them
    /// to a privacy-specific UI. Runtime policy/resource errors retain their
    /// protocol classification instead of becoming generic internal errors.
    func writeErrorFromThrown(_ error: Error, context: ChannelHandlerContext) {
        if let pfError = error as? PrivacyFilterPipelineError {
            writeStructuredError(
                message: pfError.localizedDescription,
                type: "privacy_filter",
                code: pfError.httpErrorCode,
                context: context
            )
            return
        }
        // A bare CancellationError reads "The operation couldn’t be
        // completed. (Swift.CancellationError error 1.)", never text for a
        // person. The channel is still open, so the run was stopped on this
        // side; say so in words.
        if error is CancellationError {
            writeStructuredError(
                message: L("This send was stopped before it reached the model. Nothing was sent. Try again."),
                type: "request_cancelled",
                code: "request_cancelled",
                context: context
            )
            return
        }
        writeStructuredError(
            message: error.localizedDescription,
            type: HTTPHandler.openAIErrorType(for: error),
            code: nil,
            context: context
        )
    }

    /// Backstop encoder that any concrete writer can reuse. Falls
    /// back to the existing `writeError` implementation by default
    /// so writers without a structured channel (e.g. raw JSON) still
    /// surface the message.
    func writeStructuredError(
        message: String,
        type: String,
        code: String?,
        context: ChannelHandlerContext
    ) {
        writeError(message, context: context)
    }
}

final class SSEResponseWriter: ResponseWriter {
    /// Set on a phone run that outlives its connection: every data frame is
    /// kept for the phone to replay when it comes back (docs/MOBILE_PROTOCOL.md
    /// §6.4), and the end of the stream ends the run.
    var recorder: DetachedPhoneRun?
    /// Reused per-stream encoder (channel writes are serialized on the NIO EventLoop).
    private let sseEncoder = IkigaJSONEncoder()

    private struct AgentToolTraceChunk: Encodable {
        struct Trace: Encodable {
            var phase: String
            var name: String
            var call_id: String
            var is_error: Bool?
            var end_run: Bool?
            // Owner-only detail (see `AgentToolTraceDetail`); omitted otherwise.
            var label: String?
            var category: String?
            var icon: String?
            var arguments: String?
            var result: String?
            var result_truncated: Bool?
            var duration_ms: Int?
        }

        var id: String
        var object: String
        var created: Int
        var model: String
        var choices: [StreamChoice]
        var osaurus_agent_tool: Trace
    }

    /// Router billing summary relayed verbatim in the shape the Osaurus
    /// Router itself emits (`{"osaurus": {...}}`), so the teammate's
    /// `RemoteProviderService` decodes it with the same code path.
    struct RouterSummaryRelayChunk: Encodable {
        struct Summary: Encodable {
            var request_id: String?
            var cost_micro: String
            var status: String
            var token_source: String
            var input_tokens: Int
            var output_tokens: Int
            var billed_to: String?
        }
        var osaurus: Summary
    }

    /// Says a run's step is loading its local model, or that it is loaded
    /// (`osaurus_model_load`, empty choices), on `/agents/{id}/run`.
    func writeModelLoad(
        _ state: String,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        var chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [],
            system_fingerprint: nil
        )
        chunk.osaurus_model_load = ModelLoadState(state: state, model: model)
        writeSSEChunk(chunk, context: context)
    }

    /// Relay a workspace-billed router summary to the caller of
    /// `/agents/{id}/run` so its spend chip ticks in real time.
    func writeRouterSummary(_ summary: RouterBillingSummary, context: ChannelHandlerContext) {
        let chunk = RouterSummaryRelayChunk(
            osaurus: .init(
                request_id: summary.requestId,
                cost_micro: summary.costMicro,
                status: summary.status,
                token_source: summary.tokenSource,
                input_tokens: summary.inputTokens,
                output_tokens: summary.outputTokens,
                billed_to: summary.billedTo
            )
        )
        writeSSEChunk(chunk, context: context)
    }

    func writeHeaders(_ context: ChannelHandlerContext, extraHeaders: [(String, String)]? = nil) {
        var head = HTTPResponseHead(version: .http1_1, status: .ok)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/event-stream")
        headers.add(name: "Cache-Control", value: "no-cache, no-transform")
        headers.add(name: "Connection", value: "keep-alive")
        headers.add(name: "X-Accel-Buffering", value: "no")
        headers.add(name: "Transfer-Encoding", value: "chunked")
        if let extraHeaders {
            for (n, v) in extraHeaders { headers.add(name: n, value: v) }
        }
        head.headers = headers
        context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        context.flush()
    }

    @inline(__always)
    func writeAgentToolTrace(
        phase: String,
        toolName: String,
        callId: String,
        isError: Bool? = nil,
        endRun: Bool? = nil,
        detail: AgentToolTraceDetail? = nil,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        let chunk = AgentToolTraceChunk(
            id: responseId,
            object: "chat.completion.chunk",
            created: created,
            model: model,
            choices: [],
            osaurus_agent_tool: .init(
                phase: phase,
                name: toolName,
                call_id: callId,
                is_error: isError,
                end_run: endRun,
                label: detail?.label,
                category: detail?.category,
                icon: detail?.icon,
                arguments: detail?.arguments,
                result: detail?.result,
                result_truncated: detail?.resultTruncated,
                duration_ms: detail?.durationMs
            )
        )
        writeSSEChunk(chunk, context: context)
    }

    private struct OwnerApprovalChunk: Encodable {
        var id: String
        var object: String
        var created: Int
        var model: String
        var choices: [StreamChoice]
        var osaurus_owner_approval: OwnerApprovalStatus
    }

    /// A tool call on a shared agent is waiting on (or was settled by) the
    /// agent's owner. Name only; arguments never leave the host.
    func writeOwnerApproval(
        _ status: OwnerApprovalStatus,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        writeSSEChunk(
            OwnerApprovalChunk(
                id: responseId,
                object: "chat.completion.chunk",
                created: created,
                model: model,
                choices: [],
                osaurus_owner_approval: status
            ),
            context: context
        )
    }

    private struct ParticipantMessageChunk: Encodable {
        var id: String
        var object: String
        var created: Int
        var model: String
        var choices: [StreamChoice]
        var osaurus_participant_message: ParticipantMessage.Wire
    }

    /// Someone else in a hosted conversation (the agent's owner) said
    /// something while this run was live.
    func writeParticipantMessage(
        _ message: ParticipantMessage,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        writeSSEChunk(
            ParticipantMessageChunk(
                id: responseId,
                object: "chat.completion.chunk",
                created: created,
                model: model,
                choices: [],
                osaurus_participant_message: message.wire
            ),
            context: context
        )
    }

    @inline(__always)
    func writeRole(
        _ role: String,
        model: String,
        responseId: String,
        created: Int,
        prefixHash: String? = nil,
        context: ChannelHandlerContext
    ) {
        var chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [
                StreamChoice(
                    index: 0,
                    delta: DeltaContent(role: role, content: ""),
                    finish_reason: nil
                )
            ],
            system_fingerprint: nil
        )
        chunk.prefix_hash = prefixHash
        writeSSEChunk(chunk, context: context)
    }

    @inline(__always)
    func writeContent(
        _ content: String,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        guard !content.isEmpty else { return }
        let chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [
                StreamChoice(
                    index: 0,
                    delta: DeltaContent(content: content),
                    finish_reason: nil
                )
            ],
            system_fingerprint: nil
        )
        writeSSEChunk(chunk, context: context)
    }

    @inline(__always)
    func writeFinish(
        _ model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        let chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [
                StreamChoice(
                    index: 0,
                    delta: DeltaContent(),
                    finish_reason: "stop"
                )
            ],
            system_fingerprint: nil
        )
        writeSSEChunk(chunk, context: context)
    }

    /// Emit a reasoning (thinking) delta on the OpenAI `reasoning_content`
    /// field. Routed by the HTTP handler when it decodes a
    /// `StreamingReasoningHint` sentinel in the upstream stream.
    @inline(__always)
    func writeReasoning(
        _ content: String,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        guard !content.isEmpty else { return }
        let chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [
                StreamChoice(
                    index: 0,
                    delta: DeltaContent(reasoning_content: content),
                    finish_reason: nil
                )
            ],
            system_fingerprint: nil
        )
        writeSSEChunk(chunk, context: context)
    }

    /// Emit per-token log-probabilities on OpenAI's `choices[0].logprobs` field.
    @inline(__always)
    func writeLogprobs(
        _ items: [LocalStreamTokenLogprob],
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        guard !items.isEmpty else { return }
        let chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [
                StreamChoice(
                    index: 0,
                    delta: DeltaContent(),
                    finish_reason: nil,
                    logprobs: ChatLogprobs(from: items)
                )
            ],
            system_fingerprint: nil
        )
        writeSSEChunk(chunk, context: context)
    }

    // MARK: - Tool calling (OpenAI-style streaming deltas)

    @inline(__always)
    func writeToolCallStart(
        callId: String,
        functionName: String,
        index: Int = 0,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        let delta = DeltaContent(
            role: nil,
            content: nil,
            refusal: nil,
            tool_calls: [
                DeltaToolCall(
                    index: index,
                    id: callId,
                    type: "function",
                    function: DeltaToolCallFunction(name: functionName, arguments: nil)
                )
            ]
        )
        let chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [StreamChoice(index: 0, delta: delta, finish_reason: nil)],
            system_fingerprint: nil
        )
        writeSSEChunk(chunk, context: context)
    }

    @inline(__always)
    func writeToolCallArgumentsDelta(
        callId: String,
        index: Int,
        argumentsChunk: String,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        guard !argumentsChunk.isEmpty else { return }
        let delta = DeltaContent(
            role: nil,
            content: nil,
            refusal: nil,
            tool_calls: [
                DeltaToolCall(
                    index: index,
                    id: nil,
                    type: nil,
                    function: DeltaToolCallFunction(name: nil, arguments: argumentsChunk)
                )
            ]
        )
        let chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [StreamChoice(index: 0, delta: delta, finish_reason: nil)],
            system_fingerprint: nil
        )
        writeSSEChunk(chunk, context: context)
    }

    @inline(__always)
    func writeFinishWithReason(
        _ reason: String,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        let chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [
                StreamChoice(index: 0, delta: DeltaContent(), finish_reason: reason)
            ],
            system_fingerprint: nil
        )
        writeSSEChunk(chunk, context: context)
    }

    @inline(__always)
    private func writeSSEChunk(_ chunk: some Encodable, context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: 256)
        buffer.writeString("data: ")
        do {
            try sseEncoder.encodeAndWrite(chunk, into: &buffer)
            buffer.writeString("\n\n")
            recorder?.record(String(buffer: buffer))
            Self.writeBackpressureAware(
                HTTPServerResponsePart.body(.byteBuffer(buffer)),
                context: context
            )
        } catch {
            // Log encoding error and close connection gracefully
            print("Error encoding SSE chunk: \(error)")
            context.close(promise: nil)
        }
    }

    /// Backpressure- / writability-aware SSE body write.
    ///
    /// Previously every chunk used `write(..., promise: nil)` so a write
    /// failure (broken pipe from a client that closed mid-stream) was
    /// silently swallowed and the connection lingered while the generation
    /// task kept producing into a dead socket. Here we attach a promise that
    /// closes the channel on failure — which trips the route's
    /// `closeFuture` disconnect hook and cancels the in-flight generation.
    ///
    /// We also skip the write entirely once the channel is inactive, and we
    /// only `flush()` when the channel is writable: if a slow consumer has
    /// driven the outbound buffer past NIO's high-water mark (`isWritable ==
    /// false`), the bytes stay queued (NIO applies backpressure) rather than
    /// forcing a flush that can't drain — bounding peak memory for a stalled
    /// reader.
    @inline(__always)
    static func writeBackpressureAware(
        _ part: HTTPServerResponsePart,
        context: ChannelHandlerContext
    ) {
        guard context.channel.isActive else { return }
        let promise = context.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenFailure { _ in
            context.close(promise: nil)
        }
        context.write(NIOAny(part), promise: promise)
        if context.channel.isWritable {
            context.flush()
        }
    }

    func writeError(_ message: String, context: ChannelHandlerContext) {
        writeStructuredError(message: message, type: "internal_error", code: nil, context: context)
    }

    func writeStructuredError(
        message: String,
        type: String,
        code: String?,
        context: ChannelHandlerContext
    ) {
        let encoder = IkigaJSONEncoder()
        var buffer = context.channel.allocator.buffer(capacity: 256)
        buffer.writeString("data: ")
        do {
            let err = OpenAIError(
                error: OpenAIError.ErrorDetail(
                    message: message,
                    type: type,
                    param: nil,
                    code: code
                )
            )
            try encoder.encodeAndWrite(err, into: &buffer)
            buffer.writeString("\n\n")
            recorder?.record(String(buffer: buffer))
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.flush()
        } catch {
            // As a last resort, send a minimal JSON error payload
            buffer.clear()
            buffer.writeString("data: {\"error\":{\"message\":\"")
            buffer.writeString(message)
            buffer.writeString("\",\"type\":\"")
            buffer.writeString(type)
            buffer.writeString("\"}}\n\n")
            recorder?.record(String(buffer: buffer))
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.flush()
        }
    }

    /// Emit a pre-encoded JSON object as one SSE `data:` line. Used by the
    /// legacy `/v1/completions` stream, whose `text_completion` chunk shape
    /// (`choices[].text`) differs from the chat `delta` chunks the typed
    /// helpers above emit.
    /// `transient`: the recorder keeps only the newest such frame (see
    /// `DetachedPhoneRun.recordTransient`).
    func writeRawJSONData(_ json: String, context: ChannelHandlerContext, transient: Bool = false) {
        var buffer = context.channel.allocator.buffer(capacity: json.utf8.count + 8)
        buffer.writeString("data: ")
        buffer.writeString(json)
        buffer.writeString("\n\n")
        if transient {
            recorder?.recordTransient(String(buffer: buffer))
        } else {
            recorder?.record(String(buffer: buffer))
        }
        context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
        context.flush()
    }

    func writeEnd(_ context: ChannelHandlerContext) {
        recorder?.finish()
        var tail = context.channel.allocator.buffer(capacity: 16)
        tail.writeString("data: [DONE]\n\n")
        context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(tail))), promise: nil)
        let ctx = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete {
            _ in
            ctx.value.close(promise: nil)
        }
    }

    /// Emit a single SSE comment line as a keepalive heartbeat. SSE comment
    /// lines start with `:` and are ignored by clients per the SSE spec, but
    /// they keep intermediate proxies / load balancers from idling out long
    /// tool/thinking pauses. Safe to call mid-stream.
    func writePing(_ context: ChannelHandlerContext) {
        var buf = context.channel.allocator.buffer(capacity: 16)
        buf.writeString(": ping\n\n")
        context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buf))), promise: nil)
        context.flush()
    }

    /// Emit the OpenAI `stream_options.include_usage` final chunk: an
    /// extra SSE chunk with empty `choices` and a populated `usage`
    /// field, sent right before `data: [DONE]`. Per OpenAI spec this
    /// chunk is only present when the request opts in.
    func writeUsageChunk(
        promptTokens: Int,
        completionTokens: Int,
        tokensPerSecond: Double? = nil,
        cachedPromptTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        var chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [],
            system_fingerprint: nil
        )
        chunk.usage = Usage(
            prompt_tokens: promptTokens,
            completion_tokens: completionTokens,
            total_tokens: promptTokens + completionTokens,
            tokens_per_second: tokensPerSecond,
            prompt_tokens_details: Usage.cachedPromptDetails(
                cachedPromptTokens, promptTokens: promptTokens),
            completion_tokens_details: reasoningTokens.flatMap {
                $0 > 0 ? Usage.CompletionTokensDetails(reasoning_tokens: $0) : nil
            }
        )
        writeSSEChunk(chunk, context: context)
    }

    /// Osaurus extension for measurements that do not form a complete
    /// protocol usage tuple. No missing count or rate is synthesized.
    func writeGenerationMetrics(
        _ metrics: [String: JSONValue], model: String, responseId: String,
        created: Int, context: ChannelHandlerContext
    ) {
        struct Chunk: Encodable {
            let id: String
            let object = "chat.completion.chunk"
            let created: Int
            let model: String
            let choices: [StreamChoice] = []
            let generation_metrics: [String: JSONValue]
        }
        writeSSEChunk(Chunk(id: responseId, created: created, model: model,
            generation_metrics: metrics), context: context)
    }

    /// Emit the `osaurus_artifacts` extension chunk of a hosted shared-agent
    /// run (empty `choices`; see `RemoteRunArtifacts`).
    func writeArtifactsChunk(
        _ artifacts: [RemoteRunArtifact],
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        var chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [],
            system_fingerprint: nil
        )
        chunk.osaurus_artifacts = artifacts
        writeSSEChunk(chunk, context: context)
    }

    /// Emit an Osaurus extension progress chunk for local prefill. The chunk
    /// deliberately uses empty `choices` so OpenAI-compatible text parsers can
    /// ignore it while Osaurus UI/API clients render progress.
    func writePrefillProgress(
        _ progress: PrefillProgressState,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        var chunk = ChatCompletionChunk(
            id: responseId,
            created: created,
            model: model,
            choices: [],
            system_fingerprint: nil
        )
        chunk.osaurus_prefill = progress
        writeSSEChunk(chunk, context: context)
    }
}

final class NDJSONResponseWriter: ResponseWriter {
    private var inputTokens: Int?
    private var outputTokens: Int?
    private var totalDurationNs: Int64?
    private var loadDurationNs: Int64?
    private var promptEvalDurationNs: Int64?
    private var evalDurationNs: Int64?
    private var doneReason = "stop"
    func setDoneReason(_ reason: String) { doneReason = reason }

    func setInputTokens(_ count: Int) { inputTokens = max(0, count) }
    func setOutputTokens(_ count: Int) { outputTokens = max(0, count) }
    func setTotalDurationNs(_ durationNs: Int64?) { totalDurationNs = durationNs.map { max(0, $0) } }
    func setLoadDurationNs(_ durationNs: Int64?) { loadDurationNs = durationNs.map { max(0, $0) } }
    func setPromptEvalDurationNs(_ durationNs: Int64?) { promptEvalDurationNs = durationNs.map { max(0, $0) } }
    func setEvalDurationNs(_ durationNs: Int64?) { evalDurationNs = durationNs.map { max(0, $0) } }
    func setDurations(
        totalDurationNs: Int64? = nil,
        loadDurationNs: Int64? = nil,
        promptEvalDurationNs: Int64? = nil,
        evalDurationNs: Int64? = nil
    ) {
        if let totalDurationNs { self.totalDurationNs = max(0, totalDurationNs) }
        if let loadDurationNs { self.loadDurationNs = max(0, loadDurationNs) }
        if let promptEvalDurationNs { self.promptEvalDurationNs = max(0, promptEvalDurationNs) }
        if let evalDurationNs { self.evalDurationNs = max(0, evalDurationNs) }
    }

    func writeHeaders(_ context: ChannelHandlerContext, extraHeaders: [(String, String)]? = nil) {
        var head = HTTPResponseHead(version: .http1_1, status: .ok)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/x-ndjson")
        headers.add(name: "Cache-Control", value: "no-cache, no-transform")
        headers.add(name: "Connection", value: "keep-alive")
        headers.add(name: "Transfer-Encoding", value: "chunked")
        if let extraHeaders {
            for (n, v) in extraHeaders { headers.add(name: n, value: v) }
        }
        head.headers = headers
        context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        context.flush()
    }

    func writeRole(
        _ role: String,
        model: String,
        responseId: String,
        created: Int,
        prefixHash: String? = nil,
        context: ChannelHandlerContext
    ) {
        // NDJSON doesn't send separate role chunks - they're combined with content
    }

    @inline(__always)
    func writeContent(
        _ content: String,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        guard !content.isEmpty else { return }
        writeNDJSONMessage(content, model: model, done: false, context: context)
    }

    func writeThinking(_ text: String, model: String, context: ChannelHandlerContext) {
        guard !text.isEmpty else { return }
        writeJSONObject(["model": model, "created_at": Date().ISO8601Format(),
            "message": ["role": "assistant", "content": "", "thinking": text], "done": false], context: context)
    }

    @inline(__always)
    func writeFinish(
        _ model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        writeNDJSONMessage("", model: model, done: true, context: context)
    }

    func writeFinish(
        _ model: String,
        responseId: String,
        created: Int,
        totalDurationNs: Int64? = nil,
        loadDurationNs: Int64? = nil,
        promptEvalDurationNs: Int64? = nil,
        evalDurationNs: Int64? = nil,
        context: ChannelHandlerContext
    ) {
        setDurations(
            totalDurationNs: totalDurationNs,
            loadDurationNs: loadDurationNs,
            promptEvalDurationNs: promptEvalDurationNs,
            evalDurationNs: evalDurationNs
        )
        writeNDJSONMessage("", model: model, done: true, context: context)
    }

    func writeToolCalls(
        _ invocations: [ServiceToolInvocation],
        model: String,
        totalDurationNs: Int64? = nil,
        loadDurationNs: Int64? = nil,
        promptEvalDurationNs: Int64? = nil,
        evalDurationNs: Int64? = nil,
        context: ChannelHandlerContext
    ) {
        setDurations(
            totalDurationNs: totalDurationNs,
            loadDurationNs: loadDurationNs,
            promptEvalDurationNs: promptEvalDurationNs,
            evalDurationNs: evalDurationNs
        )
        guard !invocations.isEmpty else {
            writeFinish(model, responseId: "", created: Int(Date().timeIntervalSince1970), context: context)
            return
        }

        let toolCalls = invocations.map { inv in
            [
                "function": [
                    "name": inv.toolName,
                    "arguments": Self.ollamaArguments(from: inv.jsonArguments),
                ]
            ]
        }
        let response: [String: Any] = [
            "model": model,
            "created_at": Date().ISO8601Format(),
            "message": [
                "role": "assistant",
                "content": "",
                "tool_calls": toolCalls,
            ],
            "done": true,
        ]
        writeJSONObject(response, context: context)
    }

    private static func ollamaArguments(from json: String) -> Any {
        guard let data = json.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data)
        else { return json }
        return object
    }

    @inline(__always)
    private func writeNDJSONMessage(
        _ content: String,
        model: String,
        done: Bool,
        context: ChannelHandlerContext
    ) {
        let response: [String: Any] = [
            "model": model,
            "created_at": Date().ISO8601Format(),
            "message": [
                "role": "assistant",
                "content": content,
            ],
            "done": done,
        ]
        writeJSONObject(response, context: context)
    }

    private func writeJSONObject(_ response: [String: Any], context: ChannelHandlerContext) {
        var response = response
        if response["done"] as? Bool == true, response["error"] == nil {
            response["done_reason"] = doneReason
            if let inputTokens { response["prompt_eval_count"] = inputTokens }
            if let outputTokens { response["eval_count"] = outputTokens }
            if let totalDurationNs { response["total_duration"] = totalDurationNs }
            if let loadDurationNs { response["load_duration"] = loadDurationNs }
            if let promptEvalDurationNs { response["prompt_eval_duration"] = promptEvalDurationNs }
            if let evalDurationNs { response["eval_duration"] = evalDurationNs }
        }
        if let jsonData = try? JSONSerialization.data(withJSONObject: response, options: .osaurusCanonical) {
            var buffer = context.channel.allocator.buffer(capacity: 256)
            buffer.writeBytes(jsonData)
            buffer.writeString("\n")
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.flush()
        }
    }

    func writeError(_ message: String, context: ChannelHandlerContext) {
        writeStructuredError(message: message, type: "internal_error", code: nil, context: context)
    }

    func writeStructuredError(message: String, type: String, code: String?, context: ChannelHandlerContext) {
        var error = ["message": message, "type": type]
        if let code { error["code"] = code }
        let response: [String: Any] = ["error": error, "done": true]
        if let jsonData = try? JSONSerialization.data(withJSONObject: response, options: .osaurusCanonical) {
            var buffer = context.channel.allocator.buffer(capacity: 256)
            buffer.writeBytes(jsonData)
            buffer.writeString("\n")
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.flush()
        }
    }

    func writeEnd(_ context: ChannelHandlerContext) {
        let ctx = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete {
            _ in
            ctx.value.close(promise: nil)
        }
    }
}

final class OllamaGenerateNDJSONResponseWriter {
    private var inputTokens: Int?
    private var outputTokens: Int?
    private var totalDurationNs: Int64?
    private var loadDurationNs: Int64?
    private var promptEvalDurationNs: Int64?
    private var evalDurationNs: Int64?
    private var doneReason = "stop"
    func setDoneReason(_ reason: String) { doneReason = reason }

    func setInputTokens(_ count: Int) { inputTokens = max(0, count) }
    func setOutputTokens(_ count: Int) { outputTokens = max(0, count) }
    func setTotalDurationNs(_ durationNs: Int64?) { totalDurationNs = durationNs.map { max(0, $0) } }
    func setLoadDurationNs(_ durationNs: Int64?) { loadDurationNs = durationNs.map { max(0, $0) } }
    func setPromptEvalDurationNs(_ durationNs: Int64?) { promptEvalDurationNs = durationNs.map { max(0, $0) } }
    func setEvalDurationNs(_ durationNs: Int64?) { evalDurationNs = durationNs.map { max(0, $0) } }
    func setDurations(
        totalDurationNs: Int64? = nil,
        loadDurationNs: Int64? = nil,
        promptEvalDurationNs: Int64? = nil,
        evalDurationNs: Int64? = nil
    ) {
        if let totalDurationNs { self.totalDurationNs = max(0, totalDurationNs) }
        if let loadDurationNs { self.loadDurationNs = max(0, loadDurationNs) }
        if let promptEvalDurationNs { self.promptEvalDurationNs = max(0, promptEvalDurationNs) }
        if let evalDurationNs { self.evalDurationNs = max(0, evalDurationNs) }
    }

    func writeHeaders(_ context: ChannelHandlerContext, extraHeaders: [(String, String)]? = nil) {
        var head = HTTPResponseHead(version: .http1_1, status: .ok)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/x-ndjson")
        headers.add(name: "Cache-Control", value: "no-cache, no-transform")
        headers.add(name: "Connection", value: "keep-alive")
        headers.add(name: "Transfer-Encoding", value: "chunked")
        if let extraHeaders {
            for (name, value) in extraHeaders { headers.add(name: name, value: value) }
        }
        head.headers = headers
        context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        context.flush()
    }

    func writeContent(
        _ content: String,
        model: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        guard !content.isEmpty else { return }
        writeMessage(content, model: model, done: false, context: context)
    }

    func writeThinking(_ text: String, model: String, context: ChannelHandlerContext) {
        guard !text.isEmpty else { return }
        writeJSONObject(["model": model, "created_at": Date().ISO8601Format(),
            "response": "", "thinking": text, "done": false], context: context)
    }

    func writeFinish(
        _ model: String,
        created: Int,
        totalDurationNs: Int64? = nil,
        loadDurationNs: Int64? = nil,
        promptEvalDurationNs: Int64? = nil,
        evalDurationNs: Int64? = nil,
        context: ChannelHandlerContext
    ) {
        setDurations(
            totalDurationNs: totalDurationNs,
            loadDurationNs: loadDurationNs,
            promptEvalDurationNs: promptEvalDurationNs,
            evalDurationNs: evalDurationNs
        )
        writeMessage("", model: model, done: true, context: context)
    }

    func writeError(_ message: String, context: ChannelHandlerContext) {
        writeStructuredError(message: message, type: "internal_error", code: nil, context: context)
    }

    func writeStructuredError(
        message: String,
        type: String,
        code: String?,
        context: ChannelHandlerContext
    ) {
        var error: [String: Any] = [
            "message": message,
            "type": type,
        ]
        if let code { error["code"] = code }
        let response: [String: Any] = [
            "error": error,
            "done": true,
        ]
        writeJSONObject(response, context: context)
    }

    func writeErrorFromThrown(_ error: Error, context: ChannelHandlerContext) {
        if let pfError = error as? PrivacyFilterPipelineError {
            writeStructuredError(
                message: pfError.localizedDescription,
                type: "privacy_filter",
                code: pfError.httpErrorCode,
                context: context
            )
            return
        }
        writeStructuredError(
            message: error.localizedDescription,
            type: HTTPHandler.ollamaErrorType(for: error),
            code: nil,
            context: context
        )
    }

    func writeEnd(_ context: ChannelHandlerContext) {
        let ctx = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete {
            _ in
            ctx.value.close(promise: nil)
        }
    }

    private func writeMessage(
        _ content: String,
        model: String,
        done: Bool,
        context: ChannelHandlerContext
    ) {
        let response: [String: Any] = [
            "model": model,
            "created_at": Date().ISO8601Format(),
            "response": content,
            "done": done,
        ]
        writeJSONObject(response, context: context)
    }

    private func writeJSONObject(_ response: [String: Any], context: ChannelHandlerContext) {
        var response = response
        if response["done"] as? Bool == true, response["error"] == nil {
            response["done_reason"] = doneReason
            if let inputTokens { response["prompt_eval_count"] = inputTokens }
            if let outputTokens { response["eval_count"] = outputTokens }
            if let totalDurationNs { response["total_duration"] = totalDurationNs }
            if let loadDurationNs { response["load_duration"] = loadDurationNs }
            if let promptEvalDurationNs { response["prompt_eval_duration"] = promptEvalDurationNs }
            if let evalDurationNs { response["eval_duration"] = evalDurationNs }
        }
        if let jsonData = try? JSONSerialization.data(withJSONObject: response, options: .osaurusCanonical) {
            var buffer = context.channel.allocator.buffer(capacity: 256)
            buffer.writeBytes(jsonData)
            buffer.writeString("\n")
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.flush()
        }
    }
}

// MARK: - Anthropic SSE Response Writer

/// SSE Response Writer for Anthropic Messages API format
/// Emits events: message_start, content_block_start, content_block_delta, content_block_stop, message_delta, message_stop
final class AnthropicSSEResponseWriter {
    private var messageId: String = ""
    private var model: String = ""
    private var inputTokens: Int?
    private var messageStartConfigured = false
    private var hasStartedMessage = false
    private var outputTokens: Int?
    /// Prompt tokens served from the prefix cache, known only at completion;
    /// reported in the final `message_delta` as `cache_read_input_tokens`.
    private var cachedInputTokens: Int?
    /// Reported in the final `message_delta` usage when the request set a budget.
    private var reasoningBudget: ReasoningBudgetReport?
    private var currentBlockIndex: Int = 0
    private var hasStartedTextBlock: Bool = false
    private var hasStartedThinkingBlock: Bool = false
    private var hasStartedToolUseBlock: Bool = false
    private var hasEmittedToolInputDelta: Bool = false
    private var accumulatedThinking = ""

    func writeHeaders(_ context: ChannelHandlerContext, extraHeaders: [(String, String)]? = nil) {
        var head = HTTPResponseHead(version: .http1_1, status: .ok)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/event-stream")
        headers.add(name: "Cache-Control", value: "no-cache, no-transform")
        headers.add(name: "Connection", value: "keep-alive")
        headers.add(name: "X-Accel-Buffering", value: "no")
        headers.add(name: "Transfer-Encoding", value: "chunked")
        if let extraHeaders {
            for (n, v) in extraHeaders { headers.add(name: n, value: v) }
        }
        head.headers = headers
        context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        context.flush()
    }

    /// Write message_start event
    func writeMessageStart(
        messageId: String,
        model: String,
        inputTokens: Int?,
        context: ChannelHandlerContext,
        deferUntilInput: Bool = false
    ) {
        self.messageId = messageId
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = nil
        self.cachedInputTokens = nil
        self.currentBlockIndex = 0
        self.hasStartedTextBlock = false
        self.hasStartedThinkingBlock = false
        self.hasStartedToolUseBlock = false
        self.hasEmittedToolInputDelta = false

        messageStartConfigured = true
        hasStartedMessage = false
        if !deferUntilInput { ensureMessageStart(context: context) }
    }

    func setInputTokens(_ count: Int, context: ChannelHandlerContext) {
        inputTokens = max(0, count)
        ensureMessageStart(context: context)
    }

    private func ensureMessageStart(context: ChannelHandlerContext) {
        guard messageStartConfigured, !hasStartedMessage, let inputTokens else { return }
        hasStartedMessage = true
        let event = MessageStartEvent(id: messageId, model: model, inputTokens: inputTokens)
        writeSSEEvent("message_start", payload: event, context: context)
    }

    /// Write content_block_start for a text block
    func writeTextBlockStart(context: ChannelHandlerContext) {
        guard !hasStartedTextBlock else { return }
        if hasStartedThinkingBlock || hasStartedToolUseBlock {
            writeBlockStop(context: context)
        }
        hasStartedTextBlock = true

        let event = ContentBlockStartEvent(index: currentBlockIndex, textBlock: true)
        writeSSEEvent("content_block_start", payload: event, context: context)
    }

    /// Write content_block_delta with text
    @inline(__always)
    func writeTextDelta(_ text: String, context: ChannelHandlerContext) {
        guard !text.isEmpty else { return }

        // Close any open thinking or tool_use block before opening a text block —
        // Anthropic content blocks are sequential, never nested.
        if hasStartedThinkingBlock || hasStartedToolUseBlock {
            writeBlockStop(context: context)
        }

        // Start text block if not already started
        if !hasStartedTextBlock {
            writeTextBlockStart(context: context)
        }


        let event = ContentBlockDeltaEvent(index: currentBlockIndex, text: text)
        writeSSEEvent("content_block_delta", payload: event, context: context)
    }

    /// Write content_block_stop for current block
    func writeBlockStop(context: ChannelHandlerContext) {
        // Ensure zero-argument tool_use blocks emit a valid "{}" input_json_delta
        // before content_block_stop so downstream Anthropic SSE parsers always
        // see a complete JSON object payload.
        if hasStartedToolUseBlock && !hasEmittedToolInputDelta {
            hasEmittedToolInputDelta = true
            let deltaEvent = ContentBlockDeltaEvent(index: currentBlockIndex, partialJson: "{}")
            writeSSEEvent("content_block_delta", payload: deltaEvent, context: context)
        }
        let event = ContentBlockStopEvent(index: currentBlockIndex)
        writeSSEEvent("content_block_stop", payload: event, context: context)
        currentBlockIndex += 1
        hasStartedTextBlock = false
        hasStartedThinkingBlock = false
        hasStartedToolUseBlock = false
        hasEmittedToolInputDelta = false
        accumulatedThinking = ""
    }

    /// Write content_block_start for a thinking block (Anthropic extended
    /// thinking). Idempotent — subsequent calls before a `writeBlockStop`
    /// are no-ops.
    func writeThinkingBlockStart(context: ChannelHandlerContext) {
        guard !hasStartedThinkingBlock else { return }

        // Close any open text or tool_use block first — content blocks are sequential.
        if hasStartedTextBlock || hasStartedToolUseBlock {
            writeBlockStop(context: context)
        }

        hasStartedThinkingBlock = true
        accumulatedThinking = ""
        let event = ContentBlockStartEvent(thinkingBlockAt: currentBlockIndex)
        writeSSEEvent("content_block_start", payload: event, context: context)
    }

    /// Append a thinking_delta to the currently-open thinking block. Opens
    /// the block on first call. Output tokens are accumulated alongside
    /// regular text so usage reflects total work done.
    @inline(__always)
    func writeThinkingDelta(_ thinking: String, context: ChannelHandlerContext) {
        guard !thinking.isEmpty else { return }

        if !hasStartedThinkingBlock {
            writeThinkingBlockStart(context: context)
        }


        accumulatedThinking += thinking
        let event = ContentBlockDeltaEvent(thinkingAt: currentBlockIndex, text: thinking)
        writeSSEEvent("content_block_delta", payload: event, context: context)
    }

    /// Final signed/opaque block from the actual provider. Never invent a
    /// signature or rewrite its associated thinking text.
    func writeCompletedThinkingBlock(_ value: JSONValue, context: ChannelHandlerContext) throws {
        guard case .object(let fields) = value, case .string(let type) = fields["type"] else {
            throw NSError(domain: "OsaurusAnthropicProtocol", code: 502)
        }
        if type == "thinking", case .string(let text) = fields["thinking"] {
            guard text.hasPrefix(accumulatedThinking) else {
                throw NSError(domain: "OsaurusAnthropicProtocol", code: 502,
                    userInfo: [NSLocalizedDescriptionKey: "Signed thinking differs from the streamed thinking block."])
            }
            let remainder = String(text.dropFirst(accumulatedThinking.count))
            if !hasStartedThinkingBlock { writeThinkingBlockStart(context: context) }
            if !remainder.isEmpty { writeThinkingDelta(remainder, context: context) }
            if case .string(let signature) = fields["signature"] {
                writeSSEEvent("content_block_delta", payload: ContentBlockDeltaEvent(signatureAt: currentBlockIndex,
                    signature: signature), context: context)
            }
            writeBlockStop(context: context)
        } else if type == "redacted_thinking" {
            if hasStartedThinkingBlock || hasStartedTextBlock || hasStartedToolUseBlock { writeBlockStop(context: context) }
            struct Block: Encodable {
                let type = "content_block_start"
                let index: Int
                let content_block: JSONValue
            }
            writeSSEEvent("content_block_start", payload: Block(index: currentBlockIndex, content_block: value), context: context)
            writeBlockStop(context: context)
        } else {
            throw NSError(domain: "OsaurusAnthropicProtocol", code: 502,
                userInfo: [NSLocalizedDescriptionKey: "Unsupported Anthropic thinking block type: \(type)."])
        }
    }

    func setOutputTokens(_ tokenCount: Int) {
        outputTokens = max(0, tokenCount)
    }

    func setCachedInputTokens(_ count: Int?) {
        cachedInputTokens = count.map { max(0, $0) }
    }

    func setReasoningBudget(_ report: ReasoningBudgetReport?) {
        reasoningBudget = report
    }

    /// Write tool_use block start
    func writeToolUseBlockStart(
        toolId: String,
        toolName: String,
        context: ChannelHandlerContext
    ) {
        // Close any open block (text, thinking, or prior tool_use) — content blocks are
        // sequential.
        if hasStartedTextBlock || hasStartedThinkingBlock || hasStartedToolUseBlock {
            writeBlockStop(context: context)
        }

        hasStartedToolUseBlock = true
        hasEmittedToolInputDelta = false
        let event = ContentBlockStartEvent(index: currentBlockIndex, toolId: toolId, toolName: toolName)
        writeSSEEvent("content_block_start", payload: event, context: context)
    }

    /// Write tool_use input_json_delta
    @inline(__always)
    func writeToolInputDelta(_ partialJson: String, context: ChannelHandlerContext) {
        guard !partialJson.isEmpty else { return }

        hasEmittedToolInputDelta = true
        let event = ContentBlockDeltaEvent(index: currentBlockIndex, partialJson: partialJson)
        writeSSEEvent("content_block_delta", payload: event, context: context)
    }

    /// Write message_delta with stop_reason
    func writeMessageDelta(stopReason: String, context: ChannelHandlerContext) {
        guard let inputTokens, let outputTokens else {
            writeError("Anthropic compatibility requires reported input and output token counts.", context: context)
            return
        }
        // `message_start` carried the full prompt count before the cache hit was known; the final
        // usage splits the cached prefix out of `input_tokens` the way Anthropic reports it.
        let split = AnthropicUsage.split(promptTokens: inputTokens, cachedPromptTokens: cachedInputTokens)
        let event = MessageDeltaEvent(
            stopReason: stopReason, outputTokens: outputTokens, inputTokens: split.input,
            cacheReadInputTokens: split.cacheRead, reasoningBudget: reasoningBudget)
        writeSSEEvent("message_delta", payload: event, context: context)
    }

    /// Write message_stop event
    func writeMessageStop(context: ChannelHandlerContext) {
        let event = MessageStopEvent()
        writeSSEEvent("message_stop", payload: event, context: context)
    }

    /// Write error event
    func writeError(_ message: String, context: ChannelHandlerContext) {
        writeAnthropicError(message: message, errorType: "api_error", context: context)
    }

    func writeErrorFromThrown(_ error: Error, context: ChannelHandlerContext) {
        if let pfError = error as? PrivacyFilterPipelineError {
            // Anthropic's error envelope only has type + message, no
            // explicit `code`. Fold the privacy code into the type so
            // API clients reading the type string can still detect it.
            writeAnthropicError(
                message: pfError.localizedDescription,
                errorType: "privacy_filter:\(pfError.httpErrorCode)",
                context: context
            )
            return
        }
        writeAnthropicError(
            message: error.localizedDescription,
            errorType: HTTPHandler.anthropicErrorType(for: error),
            context: context
        )
    }

    private func writeAnthropicError(
        message: String,
        errorType: String,
        context: ChannelHandlerContext
    ) {
        let error = AnthropicError(message: message, errorType: errorType)
        let encoder = IkigaJSONEncoder()
        var buffer = context.channel.allocator.buffer(capacity: 256)
        buffer.writeString("event: error\ndata: ")
        do {
            try encoder.encodeAndWrite(error, into: &buffer)
            buffer.writeString("\n\n")
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.flush()
        } catch {
            buffer.clear()
            buffer.writeString(
                "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\""
            )
            buffer.writeString(errorType)
            buffer.writeString("\",\"message\":\"")
            buffer.writeString(message)
            buffer.writeString("\"}}\n\n")
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.flush()
        }
    }

    /// Complete the stream with stop reason and close connection
    func writeFinish(stopReason: String, context: ChannelHandlerContext) {
        guard inputTokens != nil, outputTokens != nil else {
            writeError("Anthropic compatibility requires reported input and output token counts.", context: context)
            return
        }
        // Close any open block (text, thinking, or tool_use) before finishing.
        if hasStartedTextBlock || hasStartedThinkingBlock || hasStartedToolUseBlock {
            writeBlockStop(context: context)
        }

        // Write message_delta with stop reason
        writeMessageDelta(stopReason: stopReason, context: context)

        // Write message_stop
        writeMessageStop(context: context)
    }

    /// Close the connection
    func writeEnd(_ context: ChannelHandlerContext) {
        let ctx = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete {
            _ in
            ctx.value.close(promise: nil)
        }
    }

    // MARK: - Private Helpers

    @inline(__always)
    private func writeSSEEvent<T: Encodable>(_ eventType: String, payload: T, context: ChannelHandlerContext) {
        if eventType != "message_start", eventType != "error" { ensureMessageStart(context: context) }
        let encoder = IkigaJSONEncoder()
        var buffer = context.channel.allocator.buffer(capacity: 256)
        buffer.writeString("event: ")
        buffer.writeString(eventType)
        buffer.writeString("\ndata: ")
        do {
            try encoder.encodeAndWrite(payload, into: &buffer)
            buffer.writeString("\n\n")
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.flush()
        } catch {
            print("Error encoding Anthropic SSE event: \(error)")
            context.close(promise: nil)
        }
    }
}

// MARK: - Open Responses SSE Response Writer

/// SSE Response Writer for Open Responses API format
/// Emits semantic events: response.created, response.output_item.added, response.output_text.delta, etc.
final class OpenResponsesSSEWriter {
    private var responseId: String = ""
    private var model: String = ""
    private var createdAt: Int = 0
    private var proxyingProviderEvents = false
    private var hasProviderResponseSnapshot = false
    private var inputTokens: Int?
    private var outputTokens: Int?
    private var tokensPerSecond: Double?
    private var cachedInputTokens: Int?
    func setCachedInputTokens(_ count: Int) { cachedInputTokens = count }
    private var reasoningTokens: Int?
    func setReasoningTokens(_ count: Int?) {
        reasoningTokens = count.flatMap { $0 > 0 ? $0 : nil }
    }
    private var reasoningBudget: ReasoningBudgetReport?
    func setReasoningBudget(_ report: ReasoningBudgetReport?) { reasoningBudget = report }
    private var completedOutput: [OpenResponsesOutputItem] = []
    private var completedOutputIDs: Set<String> = []
    private var sequenceNumber: Int = 0
    private var currentItemId: String = ""
    private var currentOutputIndex: Int = 0
    private var accumulatedText: String = ""

    // Reasoning item state. The reasoning item lives at its own
    // `output_index` and accumulates `summary_text` deltas. Closes BEFORE
    // the message item begins, matching OpenAI Responses semantics.
    private var reasoningItemId: String = ""
    private var reasoningOutputIndex: Int = 0
    private var reasoningSummaryIndex: Int = 0
    private var accumulatedReasoning: String = ""
    private var hasOpenReasoningItem: Bool = false
    /// Reused per-stream encoder (channel writes are serialized on the NIO EventLoop).
    private let sseEncoder = IkigaJSONEncoder()

    func writeHeaders(_ context: ChannelHandlerContext, extraHeaders: [(String, String)]? = nil) {
        var head = HTTPResponseHead(version: .http1_1, status: .ok)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/event-stream")
        headers.add(name: "Cache-Control", value: "no-cache, no-transform")
        headers.add(name: "Connection", value: "keep-alive")
        headers.add(name: "X-Accel-Buffering", value: "no")
        headers.add(name: "Transfer-Encoding", value: "chunked")
        if let extraHeaders {
            for (n, v) in extraHeaders { headers.add(name: n, value: v) }
        }
        head.headers = headers
        context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        context.flush()
    }

    /// Generate the next sequence number
    private func nextSequenceNumber() -> Int {
        sequenceNumber += 1
        return sequenceNumber
    }

    /// Write response.created event to start the response
    func writeResponseCreated(
        responseId: String,
        model: String,
        inputTokens: Int? = nil,
        context: ChannelHandlerContext
    ) {
        self.responseId = responseId
        self.createdAt = Int(Date().timeIntervalSince1970)
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = nil
        self.tokensPerSecond = nil
        self.cachedInputTokens = nil
        self.reasoningTokens = nil
        self.completedOutput = []
        self.completedOutputIDs = []
        self.sequenceNumber = 0
        self.currentOutputIndex = 0
        self.accumulatedText = ""
        self.reasoningItemId = ""
        self.reasoningOutputIndex = 0
        self.reasoningSummaryIndex = 0
        self.accumulatedReasoning = ""
        self.hasOpenReasoningItem = false

        let response = OpenResponsesResponse(
            id: responseId,
            createdAt: createdAt,
            status: .inProgress,
            model: model,
            output: [],
            usage: nil
        )
        let event = ResponseCreatedEvent(sequenceNumber: nextSequenceNumber(), response: response)
        writeSSEEvent("response.created", payload: event, context: context)
    }

    /// Write response.in_progress event
    func writeResponseInProgress(context: ChannelHandlerContext) {
        let response = OpenResponsesResponse(
            id: responseId,
            createdAt: createdAt,
            status: .inProgress,
            model: model,
            output: [],
            usage: nil
        )
        let event = ResponseInProgressEvent(sequenceNumber: nextSequenceNumber(), response: response)
        writeSSEEvent("response.in_progress", payload: event, context: context)
    }

    /// Write response.output_item.added event for a new message item
    func writeMessageItemAdded(itemId: String, context: ChannelHandlerContext) {
        self.currentItemId = itemId

        let messageItem = OpenResponsesOutputMessage(
            id: itemId,
            status: .inProgress,
            content: []
        )
        let event = OutputItemAddedEvent(
            sequenceNumber: nextSequenceNumber(),
            outputIndex: currentOutputIndex,
            item: .message(messageItem)
        )
        writeSSEEvent("response.output_item.added", payload: event, context: context)
    }

    /// Write response.content_part.added event
    func writeContentPartAdded(context: ChannelHandlerContext) {
        let part = OpenResponsesOutputContent.outputText(OpenResponsesOutputText(text: ""))
        let event = ContentPartAddedEvent(
            sequenceNumber: nextSequenceNumber(),
            itemId: currentItemId,
            outputIndex: currentOutputIndex,
            contentIndex: 0,
            part: part
        )
        writeSSEEvent("response.content_part.added", payload: event, context: context)
    }

    // MARK: - Reasoning item

    /// Open a reasoning output item at the current output index. Idempotent:
    /// repeated calls before `writeReasoningItemDone(...)` are no-ops.
    func writeReasoningItemAdded(itemId: String, context: ChannelHandlerContext) {
        guard !hasOpenReasoningItem else { return }

        self.reasoningItemId = itemId
        self.reasoningOutputIndex = currentOutputIndex
        self.reasoningSummaryIndex = 0
        self.accumulatedReasoning = ""
        self.hasOpenReasoningItem = true

        let item = OpenResponsesReasoningItem(
            id: itemId,
            status: .inProgress,
            summary: []
        )
        let event = OutputItemAddedEvent(
            sequenceNumber: nextSequenceNumber(),
            outputIndex: reasoningOutputIndex,
            item: .reasoning(item)
        )
        writeSSEEvent("response.output_item.added", payload: event, context: context)
    }

    /// Append reasoning text to the open reasoning item. Implicitly opens a
    /// reasoning item with the supplied id on first call.
    @inline(__always)
    func writeReasoningDelta(
        _ text: String,
        itemId: String,
        context: ChannelHandlerContext
    ) {
        guard !text.isEmpty else { return }

        if !hasOpenReasoningItem {
            writeReasoningItemAdded(itemId: itemId, context: context)
        }

        accumulatedReasoning += text

        let event = ReasoningSummaryTextDeltaEvent(
            sequenceNumber: nextSequenceNumber(),
            itemId: reasoningItemId,
            outputIndex: reasoningOutputIndex,
            summaryIndex: reasoningSummaryIndex,
            delta: text
        )
        writeSSEEvent("response.reasoning_summary_text.delta", payload: event, context: context)
    }

    /// Close the reasoning item: emit `summary_text.done` then
    /// `output_item.done`, advance `currentOutputIndex` so the message item
    /// that follows lives at the next slot.
    func writeReasoningItemDone(status: OpenResponsesItemStatus = .completed, context: ChannelHandlerContext) {
        guard hasOpenReasoningItem else { return }

        let doneEvent = ReasoningSummaryTextDoneEvent(
            sequenceNumber: nextSequenceNumber(),
            itemId: reasoningItemId,
            outputIndex: reasoningOutputIndex,
            summaryIndex: reasoningSummaryIndex,
            text: accumulatedReasoning
        )
        writeSSEEvent("response.reasoning_summary_text.done", payload: doneEvent, context: context)

        let finalItem = OpenResponsesReasoningItem(
            id: reasoningItemId,
            status: status,
            summary: [OpenResponsesReasoningSummaryText(text: accumulatedReasoning)]
        )
        let itemDone = OutputItemDoneEvent(
            sequenceNumber: nextSequenceNumber(),
            outputIndex: reasoningOutputIndex,
            item: .reasoning(finalItem)
        )
        writeSSEEvent("response.output_item.done", payload: itemDone, context: context)
        if completedOutputIDs.insert(reasoningItemId).inserted { completedOutput.append(.reasoning(finalItem)) }

        hasOpenReasoningItem = false
        currentOutputIndex += 1
    }

    /// Write response.output_text.delta event
    @inline(__always)
    func writeTextDelta(_ text: String, context: ChannelHandlerContext) {
        guard !text.isEmpty else { return }

        accumulatedText += text

        let event = OutputTextDeltaEvent(
            sequenceNumber: nextSequenceNumber(),
            itemId: currentItemId,
            outputIndex: currentOutputIndex,
            contentIndex: 0,
            delta: text
        )
        writeSSEEvent("response.output_text.delta", payload: event, context: context)
    }

    func setInputTokens(_ count: Int) { inputTokens = max(0, count) }

    func setOutputTokens(_ tokenCount: Int) {
        outputTokens = max(0, tokenCount)
    }

    func setTokensPerSecond(_ rate: Double) {
        tokensPerSecond = rate.isFinite && rate > 0 ? rate : nil
    }

    /// Write response.output_text.done event
    func writeTextDone(context: ChannelHandlerContext) {
        let event = OutputTextDoneEvent(
            sequenceNumber: nextSequenceNumber(),
            itemId: currentItemId,
            outputIndex: currentOutputIndex,
            contentIndex: 0,
            text: accumulatedText
        )
        writeSSEEvent("response.output_text.done", payload: event, context: context)
    }

    /// Write response.output_item.done event for a completed message
    func writeMessageItemDone(status: OpenResponsesItemStatus = .completed, context: ChannelHandlerContext) {
        let messageItem = OpenResponsesOutputMessage(
            id: currentItemId,
            status: status,
            content: [.outputText(OpenResponsesOutputText(text: accumulatedText))]
        )
        let event = OutputItemDoneEvent(
            sequenceNumber: nextSequenceNumber(),
            outputIndex: currentOutputIndex,
            item: .message(messageItem)
        )
        writeSSEEvent("response.output_item.done", payload: event, context: context)
        if completedOutputIDs.insert(currentItemId).inserted { completedOutput.append(.message(messageItem)) }
        currentOutputIndex += 1
    }

    /// Write response.output_item.added event for a function call
    func writeFunctionCallItemAdded(
        itemId: String,
        callId: String,
        name: String,
        context: ChannelHandlerContext
    ) {
        self.currentItemId = itemId
        self.accumulatedText = ""  // Reset so function call args don't include prior text content

        let functionCall = OpenResponsesFunctionCall(
            id: itemId,
            status: .inProgress,
            callId: callId,
            name: name,
            arguments: ""
        )
        let event = OutputItemAddedEvent(
            sequenceNumber: nextSequenceNumber(),
            outputIndex: currentOutputIndex,
            item: .functionCall(functionCall)
        )
        writeSSEEvent("response.output_item.added", payload: event, context: context)
    }

    /// Write response.function_call_arguments.delta event
    @inline(__always)
    func writeFunctionCallArgumentsDelta(
        callId: String,
        delta: String,
        context: ChannelHandlerContext
    ) {
        guard !delta.isEmpty else { return }

        accumulatedText += delta

        let event = FunctionCallArgumentsDeltaEvent(
            sequenceNumber: nextSequenceNumber(),
            itemId: currentItemId,
            outputIndex: currentOutputIndex,
            callId: callId,
            delta: delta
        )
        writeSSEEvent("response.function_call_arguments.delta", payload: event, context: context)
    }

    /// Write response.function_call_arguments.done event
    func writeFunctionCallArgumentsDone(
        callId: String,
        context: ChannelHandlerContext
    ) {
        let event = FunctionCallArgumentsDoneEvent(
            sequenceNumber: nextSequenceNumber(),
            itemId: currentItemId,
            outputIndex: currentOutputIndex,
            callId: callId,
            arguments: accumulatedText
        )
        writeSSEEvent("response.function_call_arguments.done", payload: event, context: context)
    }

    /// Write response.output_item.done event for a function call
    func writeFunctionCallItemDone(
        callId: String,
        name: String,
        status: OpenResponsesItemStatus = .completed,
        context: ChannelHandlerContext
    ) {
        let functionCall = OpenResponsesFunctionCall(
            id: currentItemId,
            status: status,
            callId: callId,
            name: name,
            arguments: accumulatedText
        )
        let event = OutputItemDoneEvent(
            sequenceNumber: nextSequenceNumber(),
            outputIndex: currentOutputIndex,
            item: .functionCall(functionCall)
        )
        writeSSEEvent("response.output_item.done", payload: event, context: context)
        if completedOutputIDs.insert(currentItemId).inserted { completedOutput.append(.functionCall(functionCall)) }
        currentOutputIndex += 1
    }

    /// Authoritative usage only. Missing counts remain absent; text chunks
    /// are never converted into estimated usage.
    private var reportedUsage: OpenResponsesUsage? {
        guard let inputTokens, let outputTokens else { return nil }
        return .init(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            tokensPerSecond: tokensPerSecond,
            cachedInputTokens: cachedInputTokens,
            reasoningTokens: reasoningTokens.flatMap { $0 > 0 ? $0 : nil }
        )
    }

    func writeResponseCompleted(context: ChannelHandlerContext) {
        writeResponseTerminal(status: .completed, context: context)
    }

    func writeResponseTerminal(
        status: OpenResponsesStatus,
        incompleteReason: String? = nil,
        metadata: [String: String]? = nil,
        context: ChannelHandlerContext
    ) {
        var response = OpenResponsesResponse(id: responseId, createdAt: createdAt, status: status,
            model: model, output: completedOutput, usage: reportedUsage,
            metadata: metadata, incompleteReason: incompleteReason)
        response.generation_metrics = reasoningBudget.map { ["reasoning_budget": $0.jsonValue] }
        let name = "response." + status.rawValue
        struct Terminal: Encodable {
            let type: String
            let sequence_number: Int
            let response: OpenResponsesResponse
        }
        writeSSEEvent(name, payload: Terminal(type: name, sequence_number: nextSequenceNumber(), response: response), context: context)
    }

    /// The typed remote adapter supplies privacy-processed native SSE JSON
    /// before its portable projections. Proxy its exact identities/indices and
    /// terminal lifecycle instead of opening a second synthetic response.
    func writeProviderEvent(_ value: JSONValue, context: ChannelHandlerContext) throws {
        guard case .object(let fields) = value, case .string(let type) = fields["type"], !type.isEmpty else {
            throw NSError(domain: "OsaurusResponsesProtocol", code: 502,
                userInfo: [NSLocalizedDescriptionKey: "Native Responses event is missing its type."])
        }
        proxyingProviderEvents = true
        func integer(_ value: JSONValue?) -> Int? {
            guard case .number(let number) = value, number.isFinite, number >= 0,
                number < Double(Int.max), number.rounded(.towardZero) == number else { return nil }
            return Int(number)
        }
        if let sequence = integer(fields["sequence_number"]) { sequenceNumber = max(sequenceNumber, sequence) }
        if case .string(let id) = fields["response_id"], !id.isEmpty { responseId = id }
        if case .object(let response) = fields["response"] {
            if case .string(let id) = response["id"], !id.isEmpty { responseId = id }
            if case .string(let name) = response["model"] { model = name }
            if let timestamp = integer(response["created_at"]) { createdAt = timestamp }
            if !responseId.isEmpty, !model.isEmpty, integer(response["created_at"]) != nil {
                hasProviderResponseSnapshot = true
            }
        }
        writeSSEEvent(type, payload: value, context: context)
    }

    func writePrefillProgress(_ progress: PrefillProgressState, context: ChannelHandlerContext) {
        struct Progress: Encodable {
            let type = "response.prefill_progress"
            let sequence_number: Int
            let response_id: String
            let progress: PrefillProgressState
        }
        writeSSEEvent("response.prefill_progress", payload: Progress(sequence_number: nextSequenceNumber(),
            response_id: responseId, progress: progress), context: context)
    }

    /// Write error event
    func writeError(_ message: String, context: ChannelHandlerContext) {
        writeStructuredOpenResponsesError(message: message, code: "internal_error", context: context)
    }

    func writeErrorFromThrown(_ error: Error, context: ChannelHandlerContext) {
        if proxyingProviderEvents, responseId.isEmpty,
            let actualID = (error as NSError).userInfo["response_id"] as? String,
            !actualID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            responseId = actualID
        }
        if let pfError = error as? PrivacyFilterPipelineError {
            writeStructuredOpenResponsesError(
                message: pfError.localizedDescription,
                code: pfError.httpErrorCode,
                context: context
            )
            return
        }
        writeStructuredOpenResponsesError(
            message: error.localizedDescription,
            code: HTTPHandler.openResponsesErrorCode(for: error),
            context: context
        )
    }

    private func writeStructuredOpenResponsesError(
        message: String,
        code: String,
        context: ChannelHandlerContext
    ) {
        if proxyingProviderEvents && !hasProviderResponseSnapshot {
            // An early upstream failure may never supply a complete response
            // snapshot. Emit the protocol error event, carrying only known
            // identity rather than inventing a failed response object.
            struct Event: Encodable {
                let type = "error"
                let sequence_number: Int
                let code: String
                let message: String
                let param: JSONValue = .null
                let response_id: String?
            }
            writeSSEEvent("error", payload: Event(sequence_number: nextSequenceNumber(), code: code,
                message: message, response_id: responseId.isEmpty ? nil : responseId), context: context)
            return
        }
        let response = OpenResponsesResponse(
            id: responseId,
            createdAt: createdAt,
            status: .failed,
            model: model,
            output: [],
            usage: nil
        )
        let error = OpenResponsesError(code: code, message: message)
        let event = ResponseFailedEvent(sequenceNumber: nextSequenceNumber(), response: response, error: error)
        writeSSEEvent("response.failed", payload: event, context: context)
    }

    /// End the stream with [DONE] marker and close connection
    func writeEnd(_ context: ChannelHandlerContext) {
        var tail = context.channel.allocator.buffer(capacity: 16)
        tail.writeString("data: [DONE]\n\n")
        context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(tail))), promise: nil)
        let ctx = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete {
            _ in
            ctx.value.close(promise: nil)
        }
    }

    // MARK: - Private Helpers

    @inline(__always)
    private func writeSSEEvent<T: Encodable>(_ eventType: String, payload: T, context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: 512)
        buffer.writeString("event: ")
        buffer.writeString(eventType)
        buffer.writeString("\ndata: ")
        do {
            try sseEncoder.encodeAndWrite(payload, into: &buffer)
            buffer.writeString("\n\n")
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            if context.channel.isWritable {
                context.flush()
            }
        } catch {
            print("Error encoding Open Responses SSE event: \(error)")
            context.close(promise: nil)
        }
    }
}

// MARK: - Agent tool trace detail

/// Rich tool-trace fields for callers that own this Mac (loopback, or a
/// master-scoped key such as a paired phone), so they can render tool calls
/// exactly like the Mac chat UI. Never sent to agent-scoped or
/// workspace-minted callers: arguments and results may carry host data.
struct AgentToolTraceDetail: Sendable {
    static let maxArgumentsChars = 8_000
    static let maxResultChars = 16_000

    var label: String
    var category: String
    var icon: String
    var arguments: String?
    var result: String?
    var resultTruncated: Bool?
    var durationMs: Int?

    /// "started": the running label and the (secret-scrubbed) arguments.
    static func started(toolName: String, arguments: String) -> AgentToolTraceDetail {
        let (category, icon) = categoryAndIcon(toolName)
        return AgentToolTraceDetail(
            label: ToolDisplayName.friendly(for: toolName, running: true, arguments: arguments),
            category: category,
            icon: icon,
            arguments: capped(arguments, max: maxArgumentsChars).text
        )
    }

    /// "completed": the done label, the (capped) result, and the duration.
    static func completed(
        toolName: String,
        arguments: String,
        result: String,
        isError: Bool,
        duration: TimeInterval?
    ) -> AgentToolTraceDetail {
        let (category, icon) = categoryAndIcon(toolName)
        let capped = capped(result, max: maxResultChars)
        return AgentToolTraceDetail(
            label: ToolDisplayName.friendly(for: toolName, running: false, arguments: arguments, failed: isError),
            category: category,
            icon: icon,
            result: capped.text,
            resultTruncated: capped.truncated ? true : nil,
            durationMs: duration.map { Int(($0 * 1000).rounded()) }
        )
    }

    static func categoryAndIcon(_ toolName: String) -> (String, String) {
        let category = ToolCategory.from(toolName: toolName)
        return (
            String(describing: category),
            SubagentCapabilityRegistry.iconName(forToolName: toolName) ?? category.icon
        )
    }

    private static func capped(_ text: String, max: Int) -> (text: String, truncated: Bool) {
        guard text.count > max else { return (text, false) }
        return (String(text.prefix(max)), true)
    }
}

/// Start times of in-flight tool calls, keyed by call id, so "completed"
/// traces can carry a duration. Touched from concurrent tool tasks.
final class AgentToolTraceTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [String: Date] = [:]

    func start(_ callId: String) {
        lock.lock()
        starts[callId] = Date()
        lock.unlock()
    }

    func finish(_ callId: String) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return starts.removeValue(forKey: callId).map { Date().timeIntervalSince($0) }
    }
}
