//
//  LocalProbeModelSignalProvider.swift
//  osaurus
//
//  `ModelSignalProvider` for the local MLX lane, backed by vmlx-swift's
//  `probeNextToken` and `probeChoice`. Every probe asks for the model's
//  native non-reasoning mode and refuses a prompt that still opens a
//  reasoning envelope; a reading the engine could not take faithfully is
//  `.missing` with the reason.
//

import Foundation
import MLXLMCommon

enum ModelProbeError: Error, LocalizedError, Equatable {
    case modelNotResident(String)

    var errorDescription: String? {
        switch self {
        case .modelNotResident(let name):
            return "Model \(name) is not resident; a probe never loads a model."
        }
    }
}

public struct LocalProbeModelSignalProvider: ModelSignalProvider {
    public init() {}

    public func probeNextToken(_ prompt: SignalPrompt, topK: Int, classes: [SignalTokenClass]) async
        -> SignalReading<NextTokenSignal>
    {
        let probe = NextTokenProbe(
            topK: topK,
            classes: classes.map(\.engineClass),
            rejectActiveReasoningEnvelope: true
        )
        let run: MLXBatchAdapter.ProbeRun
        do {
            run = try await Self.run(prompt, request: .nextToken(probe))
        } catch {
            return .missing(reason: Self.reason(for: error))
        }
        guard case .nextToken(let result, let classTokens) = run.outcome else {
            return .missing(reason: "engine returned a different probe kind")
        }
        if result.promptOpensReasoningEnvelope {
            return .missing(reason: "prompt opens a reasoning envelope")
        }
        guard result.top.allSatisfy({ $0.logprob.isFinite }) else {
            return .missing(reason: "non-finite top-k log-probability")
        }

        var classLogprob: [String: SignalReading<Double>] = [:]
        var classTokenRecord: [String: [SignalClassToken]] = [:]
        for signalClass in classes {
            let engineClass = signalClass.engineClass
            let tokens = classTokens[engineClass] ?? []
            classTokenRecord[signalClass.rawValue] = tokens
            classLogprob[signalClass.rawValue] = Self.classReading(
                tokens: tokens, logprob: result.classLogprob[engineClass])
        }

        return .measured(
            NextTokenSignal(
                top: result.top.map { SignalTopToken(tokenId: $0.tokenID, text: $0.text, logprob: Double($0.logprob)) },
                classLogprob: classLogprob,
                classTokens: classTokenRecord,
                forwardSteps: result.forwardSteps,
                latencyMs: run.latencyMs,
                cache: SignalCacheUse(
                    promptTokens: run.promptTokens,
                    cacheHitTokens: result.cacheHitTokens,
                    prefillTokens: result.prefillTokens,
                    diskStores: run.diskStores
                ),
                source: Self.source(result.source)
            ))
    }

    public func probeChoice(_ prompt: SignalPrompt, candidates: [String], slot: SignalChoiceSlot) async
        -> SignalReading<ChoiceSignal>
    {
        let engineSlot: ChoiceSlot =
            switch slot {
            case .continuation: .continuation
            case .toolArgument(let tool, let argument): .toolArgument(tool: tool, argument: argument)
            }
        let run: MLXBatchAdapter.ProbeRun
        do {
            run = try await Self.run(
                prompt,
                request: .choice(
                    candidates: candidates,
                    slot: engineSlot,
                    options: ChoiceProbeOptions(rejectActiveReasoningEnvelope: true)
                )
            )
        } catch {
            return .missing(reason: Self.reason(for: error))
        }
        guard case .choice(let result) = run.outcome else {
            return .missing(reason: "engine returned a different probe kind")
        }
        if result.promptOpensReasoningEnvelope {
            return .missing(reason: "prompt opens a reasoning envelope")
        }
        guard result.logprob.values.allSatisfy(\.isFinite),
            result.unnormalizedLogprob.values.allSatisfy(\.isFinite)
        else {
            return .missing(reason: "non-finite candidate log-probability")
        }
        return .measured(
            ChoiceSignal(
                normalizedLogprob: result.logprob.mapValues(Double.init),
                unnormalizedLogprob: result.unnormalizedLogprob.mapValues(Double.init),
                forwardSteps: result.forwardSteps,
                trieForwardSteps: result.trieForwardSteps,
                latencyMs: run.latencyMs,
                cache: SignalCacheUse(
                    promptTokens: run.promptTokens,
                    cacheHitTokens: result.cacheHitTokens,
                    prefillTokens: result.prefillTokens,
                    diskStores: run.diskStores
                ),
                source: Self.source(result.source)
            ))
    }

    /// The model's own reply to `prompt`, in the same non-reasoning mode as
    /// the probes. Its prompt is never resumed, so nothing is cached for it.
    public static func writeText(_ prompt: SignalPrompt, maxTokens: Int) async -> SignalReading<String> {
        do {
            let text = try await MLXService.shared.generateOneShot(
                messages: prompt.messages.map { ChatMessage(role: $0.role, content: $0.content) },
                parameters: GenerationParameters(
                    temperature: nil,
                    maxTokens: maxTokens,
                    modelOptions: ["disableThinking": .bool(true)],
                    suppressProgressUI: true,
                    requestSource: .evaluation,
                    auxiliaryCacheIntent: true
                ),
                requestedModel: prompt.modelId
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? .missing(reason: "empty reply") : .measured(text)
        } catch {
            return .missing(reason: reason(for: error))
        }
    }

    static func classReading(tokens: [SignalClassToken], logprob: Float?) -> SignalReading<Double> {
        if tokens.isEmpty { return .missing(reason: "class resolved to no token") }
        if tokens.contains(where: { $0.marker == .inexact }) { return .missing(reason: "inexact class") }
        if tokens.contains(where: { $0.marker == .unverified }) {
            return .missing(reason: "class token is not a published marker")
        }
        guard let logprob else { return .missing(reason: "engine reported no class log-probability") }
        guard logprob.isFinite else { return .missing(reason: "non-finite class log-probability") }
        return .measured(Double(logprob))
    }

    private static func run(_ prompt: SignalPrompt, request: MLXBatchAdapter.ProbeRequest) async throws
        -> MLXBatchAdapter.ProbeRun
    {
        let parameters = GenerationParameters(
            temperature: nil,
            maxTokens: 1,
            modelOptions: ["disableThinking": .bool(true)],
            sessionId: prompt.cacheChainId,
            suppressProgressUI: true,
            requestSource: .evaluation
        )
        return try await MLXService.shared.probe(
            messages: prompt.messages.map { ChatMessage(role: $0.role, content: $0.content) },
            parameters: parameters,
            tools: prompt.tools.map {
                Tool(
                    type: "function",
                    function: ToolFunction(name: $0.name, description: $0.description, parameters: $0.parameters))
            },
            requestedModel: prompt.modelId,
            request: request
        )
    }

    private static func reason(for error: Error) -> String {
        if let probeError = error as? ProbabilityProbeError {
            return "probe error: \(probeError.errorDescription ?? String(describing: probeError))"
        }
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return "probe failed: \(description)"
        }
        return "probe failed: \(String(describing: error))"
    }

    private static func source(_ source: ProbeSource) -> SignalSource {
        SignalSource(
            rawLogits: source.rawLogits,
            modelId: source.modelID,
            quantization: source.quantization,
            toolCallFormat: source.toolCallFormat?.rawValue,
            reasoningParser: source.reasoningParserName
        )
    }
}

extension SignalTokenClass {
    var engineClass: TokenClass {
        switch self {
        case .toolCallStart: .toolCallStart
        case .reasoningStart: .reasoningStart
        case .endOfTurn: .endOfTurn
        }
    }
}
