//
//  GenerationDefaultsSection.swift
//  osaurus
//
//  Sampling Defaults (temperature/topP/topK/minP/repetitionPenalty/
//  maxTokens/streamInterval) for the Server settings pages. Bridged
//  through `MLXBatchAdapter.effectiveGenerationSettings` so per-request
//  overrides still win.
//

@preconcurrency import MLXLMCommon
import SwiftUI

struct GenerationDefaultsSection: View {
    @Environment(\.theme) private var theme
    @Binding var draft: VMLXServerRuntimeSettings

    var body: some View {
        ServerSettingsCard(
            section: .sampling,
            status: .engineReady,
            blurb:
                "Used when a request doesn't specify these. Leave blank to honor the model's own defaults."
        ) {
            OptionalDoubleField(
                label: "Temperature",
                placeholder: "Model default",
                help: "Lower = focused. Higher = creative. 0 picks the single most-likely token.",
                value: $draft.generation.temperature,
                clamp: 0 ... 2
            )

            OptionalDoubleField(
                label: "Top-P (Nucleus)",
                placeholder: "Model default",
                help: "Pick from the smallest set of tokens whose probabilities sum to P.",
                value: $draft.generation.topP,
                clamp: 0 ... 1
            )

            OptionalIntField(
                label: "Top-K",
                placeholder: "Model default",
                help: "Only consider the K most-likely tokens per step. 0 turns it off.",
                value: $draft.generation.topK
            )

            OptionalDoubleField(
                label: "Min-P",
                placeholder: "Model default",
                help: "Drop tokens less likely than P × the top token.",
                value: $draft.generation.minP,
                clamp: 0 ... 1
            )

            OptionalDoubleField(
                label: "Repetition Penalty",
                placeholder: "Model default",
                help: "Discourage repeats. 1.0 = off; ~1.05–1.15 is typical.",
                value: $draft.generation.repetitionPenalty,
                clamp: 0.01 ... 5
            )

            OptionalIntField(
                label: "Max Tokens",
                placeholder: "Model default",
                help: "Cap the response length per request.",
                value: $draft.generation.maxTokens
            )


            OptionalIntField(
                label: "Diffusion Denoising Steps",
                placeholder: "Model default (48)",
                help: "Speed/quality budget per canvas for block-diffusion models "
                    + "(DiffusionGemma). 16 ≈ 2× faster than the model "
                    + "default and stays coherent; below 12 quality "
                    + "degrades. Ignored by ordinary models.",
                value: $draft.generation.diffusionMaxDenoisingSteps
            )

            VStack(alignment: .leading, spacing: theme.space.s8) {
                OptionalIntField(
                    label: "Streaming Tokens Per Chunk",
                    placeholder: "1 = every token",
                    help: "Batch this many tokens before sending an SSE chunk to the client.",
                    value: $draft.generation.streamInterval
                )
                ServerSettingsPlannedBanner(
                    blurb:
                        "Validated today; the streaming coalescer bridge ships in a follow-up."
                )
            }
        }
    }
}
