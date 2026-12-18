//
//  MLXBatchAdapter+Probe.swift
//  osaurus
//
//  Read-only probability probes (vmlx-swift `probeNextToken` /
//  `probeChoice`) on the request a turn would send: the same
//  `prepareInput` rendering, the resident engine, and the same cache chain,
//  KV mode, and prefill step as `generate`.
//

import Foundation
import MLXLMCommon

extension MLXBatchAdapter {
    enum ProbeRequest: @unchecked Sendable {
        case nextToken(NextTokenProbe)
        case choice(candidates: [String], slot: ChoiceSlot, options: ChoiceProbeOptions)
    }

    enum ProbeOutcome: @unchecked Sendable {
        case nextToken(NextTokenResult, classTokens: [TokenClass: [SignalClassToken]])
        case choice(ChoiceResult)
    }

    struct ProbeRun: @unchecked Sendable {
        let outcome: ProbeOutcome
        let promptTokens: Int
        let latencyMs: Double
        let diskStores: Int?
    }

    static func probe(
        modelName: String,
        modelId: String,
        container: ModelContainer,
        buildChat: @Sendable () -> [MLXLMCommon.Chat.Message],
        buildToolsSpec: @Sendable () -> [[String: any Sendable]]?,
        generation: GenerationParameters,
        runtime: RuntimeConfig,
        request: ProbeRequest
    ) async throws -> ProbeRun {
        let maxBatchSize = InferenceFeatureFlags.mlxBatchEngineMaxBatchSize
        let soloLease: SoloGenerationGate.Lease? =
            requiresSoloLease(maxBatchSize: maxBatchSize, draftStrategy: nil)
            ? await Registry.shared.acquireSoloLease(for: modelName) : nil
        // The probe's forward passes run outside the engine's decode loop, so
        // they take the GPU exclusively.
        do {
            try await MetalGate.shared.enterDecision()
        } catch {
            if let soloLease { await soloLease.release() }
            throw error
        }
        do {
            let run = try await probeHoldingGate(
                modelName: modelName,
                modelId: modelId,
                container: container,
                buildChat: buildChat,
                buildToolsSpec: buildToolsSpec,
                generation: generation,
                runtime: runtime,
                maxBatchSize: maxBatchSize,
                request: request
            )
            await MetalGate.shared.exitDecision()
            if let soloLease { await soloLease.release() }
            return run
        } catch {
            await MetalGate.shared.exitDecision()
            if let soloLease { await soloLease.release() }
            throw error
        }
    }

    private static func probeHoldingGate(
        modelName: String,
        modelId: String,
        container: ModelContainer,
        buildChat: @Sendable () -> [MLXLMCommon.Chat.Message],
        buildToolsSpec: @Sendable () -> [[String: any Sendable]]?,
        generation: GenerationParameters,
        runtime: RuntimeConfig,
        maxBatchSize: Int,
        request: ProbeRequest
    ) async throws -> ProbeRun {
        let prepared = try await prepareInput(
            modelName: modelName,
            modelId: modelId,
            container: container,
            buildChat: buildChat,
            buildToolsSpec: buildToolsSpec,
            generation: generation,
            toolChoice: nil,
            cacheStableSystemPrefix: generation.cacheStableSystemPrefix,
            trace: nil
        )
        let engine = await Registry.shared.engine(
            for: modelName,
            container: container,
            maxBatchSize: maxBatchSize
        )

        var parameters = MLXLMCommon.GenerateParameters()
        if let step = ModelPrefillTuningStore.tunedStepSize(for: modelName)
            ?? runtime.concurrency.prefillStepSize
            ?? container.recommendedPrefillStepSize, step > 0
        {
            parameters.prefillStepSize = step
        }
        parameters.cacheChainId = generation.sessionId
        let cacheTopology = await container.cacheTopologySnapshot()
        parameters.kvMode = ModelRuntime.defaultKVMode(
            for: ServerRuntimeSettingsStore.snapshot().cache,
            modelName: modelName,
            cacheTopology: cacheTopology
        )

        let storesBefore = await snapshotDiagnostics()?.diskL2Stores
        let started = CFAbsoluteTimeGetCurrent()
        let outcome: ProbeOutcome
        let latencyMs: Double
        switch request {
        case .nextToken(let probe):
            let result = try await engine.probeNextToken(
                input: prepared.input, parameters: parameters, probe: probe)
            latencyMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
            let classTokens = await classTokenMarkers(result.resolvedClassTokens, container: container)
            outcome = .nextToken(result, classTokens: classTokens)
        case .choice(let candidates, let slot, let options):
            let result = try await engine.probeChoice(
                input: prepared.input, parameters: parameters, candidates: candidates, slot: slot, options: options)
            latencyMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
            outcome = .choice(result)
        }
        let storesAfter = await snapshotDiagnostics()?.diskL2Stores
        let diskStores: Int? =
            if let storesBefore, let storesAfter { storesAfter - storesBefore } else { nil }
        return ProbeRun(
            outcome: outcome,
            promptTokens: prepared.promptTokens.count,
            latencyMs: latencyMs,
            diskStores: diskStores
        )
    }

    /// The token each class resolved to, matched against the markers the
    /// model's tool-call and reasoning parsers publish. The engine falls back
    /// to the first token of a marker the vocabulary does not hold as one
    /// token; that token is a piece of the marker, not the marker. End-of-turn
    /// tokens are the tokenizer's and configuration's own end tokens.
    private static func classTokenMarkers(
        _ resolved: [TokenClass: [Int]],
        container: ModelContainer
    ) async -> [TokenClass: [SignalClassToken]] {
        await container.perform { (context: MLXLMCommon.ModelContext) in
            let parser = (context.configuration.toolCallFormat ?? .json).createParser()
            let toolMarkers = Set(([parser.startTag].compactMap { $0 } + parser.startTagAliases).filter { !$0.isEmpty })
            let reasoningMarkers: Set<String> =
                if let reasoning = ReasoningParser.fromCapabilityName(context.configuration.reasoningParserName) {
                    Set(([reasoning.startTag] + reasoning.startTagAliases).filter { !$0.isEmpty })
                } else {
                    []
                }
            func match(_ token: String?, _ markers: Set<String>) -> SignalMarkerMatch {
                guard let token, !token.isEmpty else { return .unverified }
                if markers.contains(token) { return .whole }
                if markers.contains(where: { $0.count > token.count && $0.hasPrefix(token) }) { return .inexact }
                return .unverified
            }
            var out: [TokenClass: [SignalClassToken]] = [:]
            for (tokenClass, ids) in resolved {
                out[tokenClass] = ids.map { id in
                    let token = context.tokenizer.convertIdToToken(id)
                    let marker: SignalMarkerMatch
                    switch tokenClass {
                    case .toolCallStart: marker = match(token, toolMarkers)
                    case .reasoningStart: marker = match(token, reasoningMarkers)
                    case .endOfTurn, .tokens: marker = .whole
                    }
                    return SignalClassToken(tokenId: id, token: token, marker: marker)
                }
            }
            return out
        }
    }
}
