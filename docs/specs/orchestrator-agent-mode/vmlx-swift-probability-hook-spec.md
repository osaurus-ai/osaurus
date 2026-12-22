# vmlx-swift probability hook: spec

Dec 17, 2026 · @Terence

## Purpose and scope

Osaurus needs to read the local model’s own probabilities at two points in a turn: whether it is about to call a tool, and which capability it would name. The runtime does not expose either today. This spec asks vmlx-swift for that, in four small deliveries.

The consumer is the Osaurus agent-mode eval harness. The signals replace hand-written routing rules, so they must be faithful to what the model would actually do.

| In scope | Out of scope |
| --- | --- |
| A read-only probe of the next-token distribution | Any change to how ordinary requests decode |
| A read-only distribution over a list of candidate strings | Prompt changes of any kind |
| Grammar-constrained tool arguments inside an ordinary agent turn | New schema keywords beyond the current subset |
| A capped prior over the candidates in a constrained choice | Fitting or storing the prior. Osaurus supplies it per request |

This spec is written from the Osaurus side and its documentation. The vmlx-swift source was not read. Where it conflicts with how the engine works, the engine wins and the conflict is reported.

## What exists today

| Area | Current state | Consequence |
| --- | --- | --- |
| Token log-probabilities | Not surfaced. Osaurus accepts `logprobs` and `top_logprobs` only to reject them with a typed error | Part 1 is new |
| Grammar mask | `json_schema` requests reach a real next-token grammar mask in the engine. `enum` supports up to 1,024 values and `anyOf` up to 128 branches | Part 2 can build on it |
| Grammar inside tool calls | Schema requests with tool-call envelopes, active reasoning, or agentic execution are rejected | Part 3 is the main gap |
| Output bias | The grammar bridge deliberately does not import the upstream output-bias helpers | Part 4 is new and must stay opt-in |
| Decoding mode | Schema requests use request-local autoregressive decoding. MTP and speculative decoding are disabled for that request only | The same rule applies here |
| Cache | Every schema request creates an independent matcher. Matcher state is never restored from a cached prompt | The same rule applies here |
| Tokenizers | The grammar adapter requires BPE with a plain ByteLevel decoder. Other families are rejected with a typed error | Parts 2 to 4 inherit this limit. Part 1 should not |

## Part 1: next-token probe

Given a prepared prompt, the engine returns the distribution over the next token without generating anything.

### Behavior

- The input is the same prepared prompt an ordinary request would use: same template, same tools, same cache prefix.
- The result holds the top-k tokens with their log-probabilities, and the total log-probability of each requested token class.
- Token classes are named by meaning, and the engine resolves them per model family. The first classes needed are: starts a tool call, starts reasoning, and ends the turn. The caller never passes family-specific token ids for these.
- Values are taken from the raw logits, before temperature, top-p, penalties, or any sampler override. The result says so.
- The probe is read-only. A generation that follows it behaves exactly as if the probe had not run.
- The probe costs about one forward step once the prefix is cached. Where possible, a generation that follows reuses that step.
- The probe works for every tokenizer family the engine can decode. It does not depend on the grammar adapter.

```swift
// Illustrative only.
enum TokenClass: Hashable { case toolCallStart, reasoningStart, endOfTurn, tokens([Int]) }

struct NextTokenProbe {
    var topK: Int
    var classes: [TokenClass]
}

struct NextTokenResult {
    var top: [(tokenID: Int, text: String, logprob: Float)]
    var classLogprob: [TokenClass: Float]
    var source: ProbeSource          // raw logits, model id, quantization
}

func probeNextToken(_ prompt: PreparedPrompt, _ probe: NextTokenProbe) async throws -> NextTokenResult
```

### Reasoning models

When the template opens a reasoning envelope, the first token says nothing about tool use. The probe reports the reasoning-start class so that the caller can see this. The caller is expected to select the model’s native non-reasoning mode for the probe, as schema requests already require.

## Part 2: choice probe

Given a prepared prompt and a list of candidate strings, the engine returns a normalized distribution over the candidates. This is the read-only form of a constrained choice.

### Behavior

- Candidates are whole strings, such as capability names. Most span several tokens, and many share a prefix.
- The engine builds the token trie of the candidates and scores each one as the product of its conditional token probabilities along its path. Scores are normalized over the candidate set.
- The slot is where the choice would be written. Two slots are needed: a plain continuation of the prompt, and the value of one named argument of one named tool. For the tool slot, the engine writes the family’s own tool-call opening up to that argument. The caller does not hand-build it.
- The result is independent of the order of the candidates.
- The candidate count follows the existing enum limit of 1,024. The number of forward steps is bounded by the number of branching points in the trie, and the engine reports it.
- Like Part 1, it is read-only and leaves no trace in a following generation.

```swift
// Illustrative only.
enum ChoiceSlot {
    case continuation
    case toolArgument(tool: String, argument: String)
}

struct ChoiceResult {
    var logprob: [String: Float]     // normalized over the candidates
    var forwardSteps: Int
}

func probeChoice(_ prompt: PreparedPrompt, candidates: [String], slot: ChoiceSlot) async throws -> ChoiceResult
```

## Part 3: constrained tool arguments

In an ordinary agent turn, the model stays free to answer in text or to call any tool. When it opens a call to a tool that carries a constraint, the grammar mask applies to that tool’s arguments only.

### Behavior

- A request may attach a JSON schema to one or more of its tools. The schema uses the existing supported subset.
- Until the model opens a call to such a tool, decoding is unchanged: no mask, and no change in decoding mode.
- From the start of that tool’s arguments to their end, the mask applies. When the arguments close, decoding returns to normal for the rest of the turn.
- A call to a tool with no constraint is unchanged.
- Completion follows the existing rule: the arguments are valid only if the grammar reaches an authorized end. Length exhaustion or a mask failure is a typed error, not a partial success.
- Osaurus uses this twice per gateway call: once with the capability name as an `enum`, and once with the named capability’s own argument schema.

## Part 4: capped prior

**Status: dropped.** The Osaurus gateway method is now provider-agnostic, and a decoding-time prior exists only on local models. Part 4 is not planned. Parts 1 and 2 are merged and serve as measuring instruments on the local eval lane. Part 3 is still wanted.

Inside a constrained choice, the caller may supply a prior over the candidates. The engine adds it to the model’s own scores, within a cap.

### Behavior

- The prior is a log-weight per candidate. It applies only inside the slot and only to that choice.
- The engine spreads each candidate’s weight along its token path, so that the total added to a complete candidate equals its weight.
- A cap, in nats, bounds the largest advantage the prior can give one candidate over another. A candidate that trails the model’s best by more than the cap cannot be selected at temperature zero.
- With no prior, or a prior of all zeros, decoding is identical to Part 3.
- The engine reports, per choice, the model’s own distribution and the distribution after the prior, so that the effect is measurable.

```swift
// Illustrative only.
struct ToolArgumentConstraint {
    var tool: String
    var schema: JSONValue
    var choicePrior: ChoicePrior?    // Part 4
}

struct ChoicePrior {
    var argument: String             // the enum argument the prior applies to
    var logWeight: [String: Float]
    var capNats: Float
}
```

## Invariants

These hold for all four parts.

1. **Off by default.** A request that uses none of this decodes byte-identically to the current pin for a fixed seed, at the same speed within noise.
2. **Nothing enters the prompt.** No instruction, marker, or prefill is added to what the model reads, other than the family’s own tool-call opening inside a probe.
3. **Probes are read-only.** A probe never changes the result of a later generation. Probe then generate equals generate alone.
4. **The cache contract is unchanged.** Prefix and SSD cache reuse behave as they do today. A probe may warm the cache and may never corrupt or shorten it. Matcher state is never restored from a cached prompt.
5. **Decoding mode changes are local.** Speculative decoding is disabled only inside a constrained span or a probe, never for the rest of the request or globally.
6. **Failures are typed.** An unsupported tokenizer, an active reasoning envelope, or an unsupported schema returns a typed error. Nothing falls back silently.
7. **No residency side effects.** A probe runs under the lease of the model already resident. It never loads, unloads, or swaps a model.
8. **Values are the model’s.** Reported probabilities come from the same logits the sampler would use, on the same quantized weights.

## Delivery order

Each part is its own pull request and its own pin in Osaurus. Parts 3 and 4 are built only if the earlier parts show that the signal is informative.

| Order | Part | Unblocks | Gate to continue |
| --- | --- | --- | --- |
| 1 | Next-token probe | The replay test of whether the model’s call probability separates turns that need a capability from turns that do not | Osaurus baselines are unchanged after the pin |
| 2 | Choice probe | The replay test of how often the correct capability is in the model’s top three | The top-three rate on the held-out set is high enough to proceed. Osaurus sets the bar after the baseline run |
| 3 | Constrained tool arguments | The gateway call itself, measured against native tools | Argument errors on gateway calls fall to the native-tool level |
| 4 | Capped prior | The contextual weights | The prior improves the held-out metrics over Part 3 alone |

## Acceptance checks

### Part 1

- At temperature zero, the probe’s top token equals the first token an ordinary generation produces from the same prompt.
- Probe then generate is byte-identical to generate alone, for a fixed seed.
- Repeating the probe returns the same values within floating-point tolerance.
- Cache telemetry shows the prefix was reused, and the probe’s latency is about one forward step.
- The tool-call-start class resolves correctly on each supported model family, shown by a case where the model does call a tool and a case where it does not.

### Part 2

- Probabilities over the candidates sum to one.
- For single-token candidates, the result equals the Part 1 distribution renormalized over those tokens.
- Reordering the candidates does not change any value.
- Candidates that share a prefix, such as `github` and `github_issues`, are scored correctly.
- At temperature zero, the top candidate equals what constrained generation (Part 3) writes into the same slot.

### Part 3

- Every constrained argument object parses and validates against its schema.
- A text-only turn, and a call to an unconstrained tool, are byte-identical to the current pin.
- An incomplete or failed constrained span returns a typed error on both the streaming and non-streaming paths.

### Part 4

- A zero prior is byte-identical to Part 3.
- The cap holds: a candidate trailing the model’s best by more than the cap is never chosen at temperature zero.
- The reported before and after distributions match what is observed over repeated sampling.

### Evidence

Each part is shown on at least one low-bit quantized model and one model in the 27B class, with tokens per second before and after.

## Open decisions

1. **Tool-call start per family.** How the engine identifies the start of a tool call for each family, and which families Part 1 covers first.
2. **Reasoning models.** Whether a probe can also be taken at the point where reasoning closes, for models that cannot turn reasoning off.
3. **Reusing the probe’s forward step.** Whether a generation that follows a probe can reuse its computation, or must repeat one step.
4. **Trie cost.** The limit on forward steps for a choice probe, and whether branches can be batched.
5. **Batch and server path.** Whether these are available on the batched serving path, or on the single-session path only at first.
6. **Generated-token log-probabilities.** Whether to also return log-probabilities for generated tokens, which would let Osaurus stop rejecting `logprobs` on its HTTP API. This is optional for the eval work.
7. **Tokenizer families.** Whether Parts 2 to 4 can extend beyond BPE with a ByteLevel decoder.
