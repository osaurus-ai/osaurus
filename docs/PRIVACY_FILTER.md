# Privacy Filter

The Privacy Filter redacts sensitive content from cloud-bound requests on its way out of your Mac and unscrubs the placeholders back on the way in.

It runs as **two independent layers**:

- **Deterministic regex** (built-ins, opt-in presets, your custom rules) — ships on, needs **zero download**, and is the default detector. This is all most users need.
- **On-device AI classifier** (opt-in) — choose from three local MLX models in **Local Models → Privacy Detection**:
  - **Rampart** ([`OsaurusAI/rampart-mlx`](https://huggingface.co/OsaurusAI/rampart-mlx), ~37 MB) — tiny, fast English BERT classifier for names, addresses, IDs, and secrets.
  - **AIguard Chinese PII** ([`OsaurusAI/aiguard-pii-chinese-mlx-8bit`](https://huggingface.co/OsaurusAI/aiguard-pii-chinese-mlx-8bit), ~633 MB, Apache-2.0) — 8-bit MLX conversion of `ZJUICSR/AIguard-pii-detection-fast` (Qwen3-0.6B) covering 21 Chinese PII entity types with minimal over-redaction on Chinese prose.
  - **OpenAI Privacy Filter** ([`mlx-community/openai-privacy-filter-bf16`](https://huggingface.co/mlx-community/openai-privacy-filter-bf16), ~2.8 GB, Apache-2.0) — broad-coverage sparse-MoE classifier adding names, addresses, dates, and free-form secrets.
  All AI models are optional and run entirely on-device, so no third-party model ever sees your raw text, even to *decide* what counts as sensitive.

The mental model is a redaction gate sitting between the chat surface and any remote provider: detect → review → scrub → send → stream back → unscrub → render. The user is never the last line of defense; the pipeline is **fail-closed** on every write path (scrub produced no substitutions, post-scrub invariant tripped → block the send, surface the reason). Fail-closed is preserved per-layer: with AI detection **on**, a missing/corrupt model still blocks; with AI detection **off**, detection runs regex-only and never blocks on the model.

> Privacy Filter is **experimental**. The regex layer covers deterministic shapes (email, URL, phone, SSN, credit cards, IBAN, AWS keys, GitHub tokens, passport, driver's license) with no model. Turn on AI detection to also catch the fuzzy shapes (names, addresses, dates, free-form secrets). Always review the redaction sheet for messages that contain things you genuinely care about.

---

## Getting Started

1. Open Settings… (`⌘,`) → **Privacy & Security** → **Privacy Filter**. The filter and its **Detection Rules** page are available immediately — no download required.
2. Turn on **Scrub Personal Data Before Sending to Cloud Providers**. The deterministic regex layer (built-ins + any presets/custom rules you enable) is now active with zero model download.
3. *(Optional)* To also catch names, addresses, and free-form secrets, install the AI model in **Local Models → Privacy Detection** — the ~2.8 GB bundle streams from Hugging Face and is SHA-256 verified file-by-file — then turn **AI Detection (On-Device Model)** on in Privacy Filter. The toggle stays disabled (with an inline install prompt) until the bundle is verified.
4. Send a chat message that contains PII — a review sheet appears showing each detected entity, the surrounding context, and a side-by-side scrubbed preview with hover-to-reveal originals. Approve → message scrubs and sends → reply streams back with placeholders unscrubbed inline.

Both toggles are sticky: they persist synchronously to `~/.osaurus/config/privacy-filter.json` so Cmd-Q immediately after toggling can't lose the state.

> Want to see exactly what your rules catch before sending anything real? The **Detection Rules** page has a built-in tester (**Test Your Rules**) — paste sample text and it shows every entity the live rule set (plus the AI model when it's on and loaded) would redact, with the placeholder each one gets.

---

## Architecture

```
                       ┌──────────────────────────────────┐
                       │  Chat → RemoteProviderService    │
                       └─────────────────┬────────────────┘
                                         │ outbound messages
                                         ▼
                       ┌──────────────────────────────────┐
                       │   PrivacyFilterPipeline          │
                       │   .applyOutbound(messages, ...)  │
                       └─────────────────┬────────────────┘
       skip-code-blocks                  │
       providerOverrides[id] == false ───┤ no-op pass-through
                                         │
                                         ▼
                       ┌──────────────────────────────────┐
                       │   PrivacyFilterEngine            │
                       │   ├─ RegexEntityDetector         │  built-in + presets
                       │   │                              │  + user custom rules
                       │   └─ openai-privacy-filter-bf16  │  BIOES decoder
                       │      (vendored PrivacyFilterKit) │  + Viterbi calibration
                       └─────────────────┬────────────────┘
                                         │ [DetectedEntity]
                                         ▼
                       ┌──────────────────────────────────┐
                       │   PrivacyReviewService           │  presenter token
                       │   → RedactionReviewSheet (UI)    │  → user approve/cancel
                       └─────────────────┬────────────────┘
                                         │ [DetectedEntity] approved
                                         ▼
                       ┌──────────────────────────────────┐
                       │   RedactionMap (per conversation)│  intern by original
                       │   → mints [PERSON_1], [EMAIL_2]… │  stable across turns
                       └─────────────────┬────────────────┘
                                         │ scrubbed messages
                                         ▼
                       ┌──────────────────────────────────┐
                       │   Post-scrub invariant           │  fail-closed if any
                       │   re-scan via RegexEntityDetector│  PII still matches
                       └─────────────────┬────────────────┘
                                         │
                                         ▼
       ┌─────────────────────────────────┴────────────────────────────┐
       │                          HTTP (cloud)                         │
       └─────────────────────────────────┬────────────────────────────┘
                                         │ streaming chunks (placeholders)
                                         ▼
                       ┌──────────────────────────────────┐
                       │   StreamingUnscrubber            │  splice between
                       │   recall(placeholder) → original │  upstream + UI
                       └─────────────────┬────────────────┘
                                         │
                                         ▼
                       Chat rendering + inline highlights
```

`applyOutbound` branches on `aiDetectionEnabled` before detection. With AI **on**, it lazy-loads the model and **fails closed** if the bundle is missing/corrupt, then calls `detect(…, useModel: true)` (regex + classifier). With AI **off**, it skips the model entirely and calls `detect(…, useModel: false)` (regex only) — no `.engineUnavailable` is ever thrown. Either way the merge, review sheet, scrub, and regex-only post-scrub leak scan are identical.

Two side channels run alongside the main path:

- **`WireTransportProbe`** captures the *post-scrub* HTTP body actually written to the network and the *pre-unscrub* inbound bytes, so the Insights view can show "this is verbatim what the cloud saw / sent back" — not the local pre-scrub copy. Without this, the Insights logs would lie by omission.
- **`SessionRedactionStore`** is a process-wide actor that holds one `RedactionMap` per privacy scope: the root chat session id, shared by that chat's subagents and delegated workers through the task-local `ChatExecutionContext.privacyScopeId`, so a value approved in the parent keeps its placeholder in every child and the same value never opens a second sheet. Next to each map it keeps the conversation policy (`ask` / `autoRedact` / `off`), per-category answers ("always" or "never redact emails in this conversation"), and a per-scope review lock that runs one detect → review pass at a time, so parallel subagents queue instead of racing. `invalidate(_:)` wipes all of it on chat close / reset / switch; `forget(_:)` (the composer chip's "Forget Redactions in This Conversation") drops the map and category answers but keeps the policy. The map is used by the inline-highlight renderer (chat UI) and by the streaming unscrubber on multi-turn conversations so `[PERSON_1]` from turn 2 still resolves on turn 6.

---

## Detection

Detection runs as a **regex layer** (always) plus an **optional AI classifier**, and unions the results. The merge is by `(category, range)` — overlapping detections from different sources collapse to one entity in the review sheet. The regex layer (sections 1–3 below) needs no model and is the default; the classifier (section 4) only participates when `aiDetectionEnabled` is on and the bundle is loaded (`detect(useModel:)` gates this).

### 1. Built-in regex (`RegexEntityDetector`)

Deterministic patterns toggled per-category in **Privacy → Rules → Detection Patterns**. Each toggle controls BOTH the detection pass and the post-scrub leak check — turning a category off here means Osaurus won't flag it AND won't block a send that leaks it. The settings copy is explicit about that trade-off so users don't think the leak check is independent.

| Category         | Pattern                                              |
| ---------------- | ---------------------------------------------------- |
| `phone`          | US-style 10–12 digit phone numbers, ± separators     |
| `email`          | Standard `local@domain.tld` addresses                |
| `url`            | `http(s)://…` URLs with a scheme                     |
| `accountNumber`  | US SSN + Luhn-valid credit card numbers              |

**Numbers read out as words.** Dictation and voice transcripts write a number said aloud digit by digit ("four one five, five five five, zero one three two"). Runs of seven or more digit words (with "oh" for zero after a digit, "double"/"triple", and commas or dashes between groups; a full stop ends the run) are read as their digits and judged by the same phone and card built-ins, presets and custom rules, which must match the whole number. Anything they would flag typed is flagged spoken, under the same toggles and checks (Luhn included), and the spoken words are what get the placeholder (`SpokenNumberDetector.swift`). Amounts said as numbers ("four hundred and fifteen") are not read. Email addresses said aloud ("john dot smith at example dot com", with "underscore" and "dash"/"hyphen") are read the same way when they end in "dot" and a known ending (com, org, a country code…), and judged by the `email` built-in. The speech recogniser often drops "dot" altogether ("john smith at examplecom"): in a sentence about email (email, mail, address, send, write, reach, contact) a word after "at" ending in com, org, net, edu or gov, or an already written domain, counts as the address too. When the name before "at" was said plainly ("john smith at …"), only the domain is redacted as the email: whether the name is part of the address cannot be told, and it is left to name detection (the AI model) rather than overlapping it.

### 2. Preset rules (`PrivacyRulePresets`)

Opt-in patterns for common secrets and IDs, shipped disabled. Enable individually under **Privacy → Rules → Preset Rules**. Current presets:

| ID                  | Detects                                        |
| ------------------- | ---------------------------------------------- |
| `driversLicense`    | US state driver's license number heuristic     |
| `passport`          | US passport number heuristic                   |
| `iban`              | IBAN (ISO 13616 country prefix + check digits) |
| `awsKey`            | AWS access key IDs                             |
| `githubToken`       | GitHub personal access tokens                  |

Adding a preset to the ship-list extends the table here and the corresponding localization keys in `Localizable.xcstrings`.

### 3. Custom rules

User-defined rules from **Privacy → Rules → Custom Rules**. The editor sheet has two modes (`PrivacyRule.kind`):

- **Simple** (`.builder`) — a no-regex builder for non-technical users. Pick a **match type** and type literals; Osaurus generates an escaped, always-valid pattern (`RuleBuilder.compile()` via `NSRegularExpression.escapedPattern(for:)`), so a malformed regex is impossible by construction. Match types:

  | Match type       | Matches                                                | Generated shape         |
  | ---------------- | ------------------------------------------------------ | ----------------------- |
  | `exactWord`      | Whole word(s)/phrase(s), word-bounded                  | `\b(?:term1\|term2)\b`  |
  | `anyOfTerms`     | Any of a list of literals, anywhere (the "redact this list of strings" mode) | `(?:term1\|term2)`      |
  | `startsWith`     | A token that starts with one of the terms              | `\b(?:term)[\w.\-]*`    |
  | `endsWith`       | A token that ends with one of the terms                | `[\w.\-]*(?:term)\b`    |
  | `contains`       | A token that contains one of the terms                 | `[\w.\-]*(?:term)[\w.\-]*` |
  | `numberSequence` | A run of digits of a configurable length               | `\b\d{min,max}\b`       |
  | `betweenMarkers` | Everything between a start and end marker (non-greedy) | `start[\s\S]*?end`      |

- **Regex** (`.regex`, the default and the only shape older config files know) — a raw `NSRegularExpression` pattern. Validated through `safeCompile` in the editor *before* save (bad regex never reaches disk); at detection time bad rules are silently dropped (forward-compat: an old rule that no longer compiles can't crash the pipeline). Max pattern length is 512 chars to bound the matcher's work.

Both modes share two extras:

- **Case sensitivity** (`caseSensitive`, default `true`) — uncheck to match case-insensitively (compiles with `.caseInsensitive`). Defaults to `true` to preserve the historical behavior.
- **Custom placeholder label** (`placeholderLabel`, optional) — mint `[CUSTOMER_1]` instead of the category default `[SECRET_1]`. Sanitized to uppercase ASCII letters so the inbound `StreamingUnscrubber` (which only recognizes `[A-Z]+_<digits>` tokens) can still restore it.

A live test panel in the editor shows the generated pattern and what it matches against sample text as you type. The **Detection Rules** page also has an all-rules tester (**Test Your Rules**) (see Getting Started) that runs the entire effective rule set at once.

### 4. On-device classifier (opt-in)

This layer is **off by default** and only runs when `aiDetectionEnabled` is on and the bundle is installed; the ~2.8 GB model is never downloaded otherwise. It adds the fuzzy categories regex can't model (`person`, `address`, `date`, `secret`).

The detection model is [`openai/privacy-filter`](https://huggingface.co/openai/privacy-filter) — OpenAI's bidirectional 1.5B-parameter / ~50M-active sparse-MoE token classifier, Apache-2.0 licensed. Sparse-MoE matters here: only ~50M of those 1.5B parameters fire per token, which is why a 2.8 GB BF16 model is practical to run locally per outbound request. Osaurus ships the MLX conversion at [`mlx-community/openai-privacy-filter-bf16`](https://huggingface.co/mlx-community/openai-privacy-filter-bf16).

The vendored `PrivacyFilterKit` decodes the model's BIOES-tagged token output with Viterbi calibration (`viterbi_calibration.json`) so adjacent tokens collapse into one span — `"John"` `"Doe"` becomes one `person` entity instead of two. The model's eight native categories (`person`, `email`, `phone`, `url`, `address`, `date`, `accountNumber`, `secret`) map 1:1 onto Osaurus's `EntityCategory` via `EntityCategory.init(_:)`.

Categories the classifier emits that aren't backed by a regex layer (`address`, `person`, `date`, `secret`) are model-only.

---

## Placeholder Wire Format

Placeholders are emitted as `[CATEGORY_N]` where `N` is per-category, per-conversation:

```
[PERSON_1]    [PERSON_2]    [PERSON_3]
[EMAIL_1]     [EMAIL_2]
[PHONE_1]
[URL_1]       [URL_2]
[ADDR_1]
[ACCT_1]
[DATE_1]
[SECRET_1]
```

`RedactionMap` interns by original string so `"Alice"` appearing five times in one conversation is always `[PERSON_1]`. The same original in a different conversation gets a fresh map and starts indices over at 1. Stability across turns matters because the model often refers back to entities ("about [PERSON_1]'s preference…") and the unscrubber needs to recall the original on the way back.

The category prefix is kept short (`PERSON`, `EMAIL`, `URL`, `ACCT`, `ADDR`, `PHONE`, `DATE`, `SECRET`) so the model doesn't waste attention on verbose placeholders.

A custom rule may override the prefix with its own `placeholderLabel` (e.g. `[CUSTOMER_1]`). To keep numbering collision-free, `RedactionMap` keys its counters by the **effective prefix string** (the custom label, or the category default), not by `EntityCategory` — so two rules that share a label across different categories still mint distinct tokens (`[TAG_1]`, `[TAG_2]`) rather than colliding. Labels are constrained to `[A-Z]+` so the `[A-Z]+_<digits>` tokens still round-trip through `StreamingUnscrubber` on the inbound side.

---

## Fail-Closed Guarantees

The pipeline throws — never silently sends — on six distinct failure modes. `RemoteProviderService` catches the typed `PrivacyFilterPipelineError` and surfaces a non-generic chat-bubble error instead of the standard "Error: …" rendering.

| Error case                | When it fires                                                                                          | What the user sees                                                  |
| ------------------------- | ------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------- |
| `.reviewCanceled`         | User dismissed the review sheet or the awaiting task was cancelled                                     | "Privacy Filter: review canceled."                                  |
| `.engineUnavailable(d)`   | **AI detection on** but model bundle is missing / failed to load (regex-only sends never hit this — they don't load the model) | Points at **Settings → Privacy & Security** to re-download (Local Models → Privacy Detection) or turn AI detection off |
| `.scrubNoOp(count)`       | User approved N entities but the substitution produced zero changes (`entity.original` doesn't match the wire text — almost always a bug) | "N approved redaction(s) didn't apply. Please report."              |
| `.scrubLeaked(counts)`    | Post-scrub re-scan of the outbound payload found PII the substitution missed. Send is blocked         | Per-category counts of what leaked, no raw values                   |
| `.reviewRequiresInteractive(count)` | A non-interactive request (HTTP API, plugin, P2P) hit fresh detections with `requireReviewForNonInteractive` on. The review sheet is never presented for non-UI origins — even when a chat window is open — so the send fails closed instead of hanging the client | A 422 (`privacy_filter_review_required`) telling the client to approve in the app chat, flip the setting, or disable the filter for the provider |
| (review cancel via Cmd-.) | `withTaskCancellationHandler` resolves the suspended continuation as `.canceled`                       | Same as `.reviewCanceled`                                            |

The post-scrub invariant only re-scans categories whose built-in regex is enabled. A user who explicitly turned off `phone` detection won't trip the leak check on a phone number — consistent with the principle that the same toggle controls both halves.

---

## The Review Sheet

### When it asks

Each detection is tagged with where it came from (`PrivacySegmentOrigin`): your message, a tool result, or the model's own text (earlier replies and tool-call arguments). Whether a fresh detection needs review is decided in this order:

1. **Never Redact** — values (case-insensitive) and domains (host and subdomains) in `neverRedact` are dropped from detection and from the leak check.
2. **Category answers** for this conversation — "never redact" drops the item; "always redact" redacts it without asking.
3. **Conversation policy** — `off` sends the conversation as written (the map is kept so earlier placeholders in replies still resolve); `autoRedact` redacts everything without asking; `ask` continues.
4. **Origin** — your message always asks; tool results follow `toolResultPolicy` (default ask); the model's own text follows `modelOutputPolicy` (default redact automatically), since it only repeats text the model already received.

A conversation without its own policy follows `defaultReviewPolicy`. Items redacted without asking are still interned and highlighted like reviewed ones.

Callers nobody can answer a sheet for send with `PrivacyReviewMode.autoScrub`, which skips all four steps' asking and redacts every fresh detection: Computer Use steps, workflow agent steps, workflow inference steps (text, schema-bound, and an agentic step's final answer), and automations' Ask a Model action. They never reach `.reviewRequiresInteractive`; nothing goes out unredacted, and replies are unscrubbed as usual.

### The sheet

The sheet is titled **Review Before Sending** and names the destination (Osaurus Cloud for the managed router, else the provider name). It opens compact:

1. **Grouped list** — rows grouped by origin ("From your message", "From the web_fetch tool", "From the model's own text"), with **Redact all** above. Each row's switch drops a false positive; its ⋯ menu adds the value or its domain to **Never Redact** (saved to Settings on Send) or answers for the whole category in this conversation. The selected row shows the outgoing text inline; **Show full message** opens the side-by-side outgoing preview, which uses the same `NSTextView` + `RedactionHighlighter` stack as the chat bubbles so the hover UX matches the inline highlights below.
2. **For the rest of this conversation** — Ask about new items / Redact automatically / Turn filter off. This replaces the old "Always approve in this conversation" checkbox; the same choice is on the composer chip.
3. **Send / Cancel** — Send is the default action (Return), Esc cancels, ↑/↓ move the selection and Space toggles it. Cancel aborts the request and discards every choice staged in the sheet; the chat surface doesn't move and no HTTP fires.

Reviews are routed to the window that owns the conversation and queued there, so two subagents that need review at once show two sheets one after the other instead of the second cancelling the first.

### The composer chip

When the filter applies to the selected cloud provider, the composer shows a privacy chip: **Review**, **Auto** or **Off**, plus the number of values redacted so far. Its menu switches the conversation policy (also before the first send), resets it to the default, lists the conversation's redactions with **Stop redacting** per value (`RedactionMap.stopRedacting`: later sends carry the value as written while its placeholder keeps resolving in replies), forgets the conversation's redactions, and opens Privacy Filter settings. When the selected model's turns will go end-to-end encrypted (see [Encrypted Models](#encrypted-models)), the chip shows a lock and its menu adds an **Encrypted Model** line naming the policy that applies instead. With that policy **Off** (the default) the chip is hidden on encrypted turns, since there is nothing for it to set; the composer's **Encrypted** pill takes its place.

Cancel is a *typed* cancel: `PrivacyReviewService.review` returns `.canceled`, the pipeline throws `PrivacyFilterPipelineError.reviewCanceled`, and the request layer aborts. Earlier versions returned a sentinel `([], map)` empty-message tuple, which silently produced malformed cloud requests when callers forgot to check.

---

## Chat-side Inline Highlights

Once a message ships, the chat surface replaces every placeholder with the original locally (via the conversation's `RedactionMap`) but visually marks each substitution. The renderer stack:

- `NativeMessageCellView` → `NativeMarkdownView` (the body) + `NativeThinkingView` (the thinking trace)
- `SelectableNSTextView` (custom `NSTextView` subclass) hosts the rendered attributed string
- `RedactionHighlighter` walks `NSTextStorage` and applies an underline + accent-tinted span to every original-value range
- `RedactionHoverController` tracks the mouse over those spans; hovering shows an `NSPopover` whose title/subtitle differ by direction (`outbound`: "Replaced with [PERSON_1]" → "stays on this device"; `inbound`: "Restored from [PERSON_1]" → "the original was unscrubbed locally"; `preview`: "Original value" → "stays on your Mac")

The hover tooltip's `Direction` enum is the single signal that lets the same component serve the chat bubble (placeholder ↔ original) and the review sheet's preview (placeholder → original) without forking the renderer.

---

## Insights Verification

Open Settings… (`⌘ ,`) → **Insights** → pick a Cloud inference request → **Request** / **Response** tabs. Each tab has a sub-section labelled **Server Request** / **Server Response** showing the bytes captured by `WireTransportProbe` — i.e. the exact JSON sent to OpenAI / Anthropic / etc., and the exact stream that came back BEFORE the unscrubber ran.

This is the verification surface for "did the redaction actually take?" — if you see `[EMAIL_3]` in the Server Request body and `alice@example.com` in your local message, the filter worked. The pre-scrub local copy lives in **Request → Local** for comparison.

### Voice calls from the phone

A paired phone starting a voice call on a cloud model the filter runs for asks the owner, for that call only, to keep reviewing, auto-accept every detection (redacted with no review, as in Computer Use) or turn the filter off (turns sent as written). The choice rides on each call turn as `osaurus_privacy` and is honoured only for the owner on the Secure Channel; nothing in the settings changes (`VoiceCallPrivacy`, docs/MOBILE_PROTOCOL.md §6.5).

---

## Settings Surface

```
Settings → Privacy & Security  ← drill-in pages always render; no model required
├── Data Collection (Share Anonymous Usage Data, Send Crash Reports)
│
├── Privacy Filter  (PrivacyTab.overview)
│   ├── Filter
│   │   ├── Scrub Personal Data Before Sending to Cloud Providers (master toggle — regex layer, no download)
│   │   ├── AI Detection (On-Device Model)
│   │   │   ├── (model ready)   toggle for aiDetectionEnabled
│   │   │   └── (no model)      disabled + link → Local Models → Privacy Detection
│   │   ├── (no-detector note)  shown when enabled but nothing can detect
│   │   │                       (AI off + all built-ins off + no presets/customs)
│   │   ├── Detection Model (link → Local Models → Privacy Detection)
│   │   └── Skip Code Blocks (fenced + inline)
│   ├── End-to-End Encryption
│   │   ├── Encrypt Chats With Attested Models (app flag `ai.osaurus.router.encryptedChat`, on unless switched off)
│   │   └── Filtering for Encrypted Turns (Off by default / Relaxed / Same as cloud models; shown when the filter and the flag are on)
│   ├── Review  (hidden while the master toggle is off)
│   │   ├── When New Items Are Found (Ask me / Redact automatically)
│   │   ├── Tool Results (Ask me / Redact automatically)
│   │   ├── Model's Own Output (Ask me / Redact automatically)
│   │   └── Require Review for Background Requests
│   ├── Never Redact (values and domains; add here or from a review row's menu)
│   ├── Per-Provider (override toggles keyed by RemoteProvider.id; Osaurus Cloud labelled)
│   └── Conversation Privacy → Forget Redactions in Every Conversation
│
├── Activity Log (Keep Activity History, Store Prompts and Responses, Review Activity in Insights)
│
├── Detection Rules  (PrivacyTab.rules)
│   ├── Detection Patterns (built-in toggles)
│   ├── My Regions
│   ├── Preset Rules (all opt-in)
│   ├── Custom Rules (Simple builder / Regex editor sheet)
│   └── Test Your Rules (paste text → see every rule's hits + placeholder)
│
└── Data & Storage  (PrivacyTab.storage — encryption, backup, file history; see STORAGE.md)

Local Models → Privacy Detection  ← install, re-verify, remove the detection model
```

The pages render immediately — the deterministic regex layer needs no model, so gating the whole UI behind a 2.8 GB download would hide a fully working feature. The detection model is installed and managed in **Local Models → Privacy Detection** (older links to the `model` sub-tab forward there), and the model in use is chosen in **Models → Model Defaults → Privacy Detection**. The **AI Detection** toggle is the only control that requires the bundle: it's disabled with a link to install until the model verifies, and removing the model flips `aiDetectionEnabled` back off so the UI can't claim AI detection while the bundle is gone.

---

## Configuration Reference

| Setting                  | Default | Description                                                                                       |
| ------------------------ | ------- | ------------------------------------------------------------------------------------------------- |
| `enabled`                | `false` | Master toggle. When false the pipeline never invokes detection. Does **not** require the model — the regex layer runs on its own. |
| `aiDetectionEnabled`     | `false`* | Opt into the on-device AI classifier. When on, the pipeline loads the model and **fails closed** if it's missing; when off, detection is regex-only and never blocks on the model. *Fresh installs default `false` (regex-only, no download). A legacy config file missing this key decodes to `true` so users who already had the model keep AI detection on. |
| `skipCodeBlocks`         | `true`  | Skip fenced (` ``` `) + inline (` ` `) code spans.                                                |
| `defaultReviewPolicy`    | `ask`   | Personal data in your messages: `ask` (review sheet) or `autoRedact` (redact without asking). Each conversation can override it, including `off`. Legacy `alwaysApproveByDefault: true` migrates to `autoRedact`. |
| `toolResultPolicy`       | `ask`   | Same choice for tool results sent back to the model during a turn.                                 |
| `modelOutputPolicy`      | `autoRedact` | Same choice for the model's own earlier replies and tool-call arguments.                      |
| `neverRedact`            | `[]`    | `{kind: value|domain, text}` entries always sent as written; skipped by detection and the leak check. |
| `builtinPatternEnabled`  | all on  | Per-category toggle (`phone` / `email` / `url` / `accountNumber`). Controls detection + leak check together. |
| `presetRules`            | `{}`    | Opt-in preset toggles by preset id. Missing keys → disabled.                                       |
| `customRules`            | `[]`    | User-defined `PrivacyRule` array (name, category, `kind` + raw `pattern` or `builder` spec, `caseSensitive`, optional `placeholderLabel`, enabled). |
| `providerOverrides`      | `{}`    | Per-provider enable map keyed by `RemoteProvider.id.uuidString`. Missing keys → true.             |
| `confidentialModelPolicy` | `off` | Filtering for turns sent end-to-end encrypted to an attested enclave: `off`, `relaxed` or `sameAsCloud`. See [Encrypted Models](#encrypted-models). Missing or unknown values decode as `off`. Schema 4 moved the default from `relaxed` to `off`: a file written before schema 4 that stored `relaxed` (the old default) decodes as `off` once; `sameAsCloud`, and any choice saved at schema 4 or later, is kept. |

Stored at `~/.osaurus/config/privacy-filter.json`. The `Codable` decoder is hand-rolled (not synthesized) so new fields land with safe defaults instead of failing the whole decode when an older on-disk config file is missing them — turning on the master toggle in a future Osaurus that grows a new setting will never reset the user's other choices.

---

## Storage

| Path                                                                        | Contents                                                                            |
| --------------------------------------------------------------------------- | ----------------------------------------------------------------------------------- |
| `~/.osaurus/config/privacy-filter.json`                                     | User configuration (plaintext, atomic write)                                        |
| `~/.osaurus/aux-models/openai-privacy-filter-bf16-v1/`                      | Model bundle (`config.json`, `model.safetensors`, `tokenizer.json`, calibration)    |
| `~/.osaurus/aux-models/openai-privacy-filter-bf16-v1/osaurus-manifest.json` | Locally generated SHA-256 manifest used by **Re-verify**                            |

The manifest is synthesized from Hugging Face's `/api/models/.../tree/main` payload at download time (LFS files expose `lfs.oid` which is a real SHA-256). The upstream repo doesn't ship one, so this is Osaurus's own integrity record. Re-verify re-hashes every required file and reports mismatches without re-downloading.

`SessionRedactionStore` is in-memory only — placeholder maps don't persist across app restarts, and each chat session has its own entry keyed by `sessionId`. **Forget Redactions in Every Conversation** in the Overview tab clears the live actor state; the next outbound send mints fresh placeholders.

Each map also records SHA-256 digests of the message segments it scanned on sends that shipped. Detection always covers the latest user turn, plus any earlier segment the map has not scanned. A chat reopened after a restart, or one whose map was forgotten or evicted, therefore has its history detected and reviewed again with the next message rather than resent as written.

---

## Per-Provider Overrides

The Providers tab lets you disable the filter for a specific cloud provider. Common reasons:

- A provider you trust to not log (e.g. an on-prem self-hosted deployment) doesn't need the redaction overhead
- A provider whose API rejects the placeholder shape (extremely rare — `[PERSON_1]` is plain text and the model treats it as a token sequence)
- Debugging — turn off scrubbing for one provider while diagnosing model behavior

Overrides are keyed by `RemoteProvider.id` (UUID) so renaming or re-creating a provider doesn't accidentally drop the user's preference; missing entries default to enabled.

---

## Encrypted Models

Some Osaurus Router models (NEAR AI) run inside a hardware enclave (Intel TDX with confidential GPUs). The router reports a privacy level per model (`standard`, `tee` or `e2ee`), and the model picker labels them **TEE** or **Encrypted**. The router contract is in the router repo's `docs/confidential-inference.md`.

With **Encrypt Chats With Attested Models** on, a turn to an `e2ee` model goes through `TEEChatTransport` instead of the normal route:

1. **Attest.** Fetch the enclave's attestation report with a fresh nonce and verify it on device (`TEEAttestationVerifier`): Intel quote, nonce binding, no debug mode, measured configuration, and the encryption key bound to the attested signer. Results are cached for a bounded time.
2. **Filter.** Run this pipeline with `confidential: true`, so `confidentialModelPolicy` applies.
3. **Encrypt.** Seal the whole chat request (messages, images, tools, sampling, `response_format`, `max_tokens`) into one Padme-padded frame to the enclave's key with a fresh reply key (`TEECipher`, [NEAR E2EE v4](https://docs.near.ai/cloud/guides/e2ee-chat-completions), ECDSA suite). Only the model id and `stream` stay readable, and both are bound into the ciphertext. The app also declares `max_tokens` to the router, which holds credits for it and cuts off a stream that runs past it. The router sees metadata (account, model, sizes, timing, token counts) but no content.
4. **Decrypt and check.** `TEEStreamDecoder` authenticates each `encrypted_event` frame against its sequence number and the salt pinned from the first frame, and requires NEAR's authenticated `encrypted_end` (an `encrypted_abort` carries the enclave's error). That catches dropped, reordered, replayed and truncated frames, and any plaintext or unknown event in the stream. It also checks the router's trailer (byte count and SHA-256 of what was relayed) to catch framing errors.
5. **Verify the receipt.** After the stream, fetch the enclave-signed receipt and check it against the request and response hashes and the attested key (`TEEReceiptVerifier`). Only model-signed receipts are accepted. The result shows in the reply's **…** menu: *Verified by the model enclave*, *Verifying receipt…* or *Receipt not verified*. The trailer hash alone proves nothing, because the router computes it; the receipt is the authenticity check.

`confidentialModelPolicy`:

| Value | Behaviour on an encrypted turn |
| ----- | ------------------------------ |
| `off` (default) | Not filtered: only the enclave can read the turn. Existing redaction maps still resolve placeholders in replies. |
| `relaxed` | No review sheet (`.autoScrub`). People, emails, phones, addresses, dates and URLs go as written. Secrets, account numbers, and anything an enabled preset or custom rule matches are still redacted, even when the category is otherwise relaxed. |
| `sameAsCloud` | Same filtering as any cloud provider. |

**Fallback.** If encryption can't be set up (flag off, attestation fails, or the router or enclave refuses the request before any output), the turn is resent once on the normal route under `TEEChatTransport.plaintextOnly`, which re-runs the **full** filter with cloud rules and shows the turn as not encrypted. A failure after output has started is reported as an error and never resent in plaintext. A fallback marks the model in `TEEVerificationCenter.plaintextFallbacks`, so the composer pill reads **Not encrypted** with an open lock until a later turn to that model completes encrypted.

**In the app.** `ModelPickerItem.goesEncrypted(enabled:)` is the one check for "this model's turns go encrypted" (an `e2ee` model with the flag on). The chat picker lists those models first under an **Encrypted** heading with a lock on each row, and the Cloud browser sorts them first with an **Encrypted** badge; hovering either shows a plain-language card (`EncryptedChatExplainer.swift`). When one is selected, the model chip shows a green lock and the composer shows an **Encrypted** pill whose card (click to keep it open) adds how the Privacy Filter treats these turns and a **Privacy Settings…** link. Each encrypted reply shows a lock after its action buttons; its tooltip reads the receipt state live.

---

## Threading and Persistence Notes

- `PrivacyFilterStore.save(_:)` is **synchronous**. Earlier versions deferred the JSON write through `Task.detached`, which let Cmd-Q race the write and reset the toggle to off on next launch. The encode + atomic write of the ~1 KB config is microseconds; main-thread cost is negligible.
- `snapshot()` is `nonisolated` and reads from a lock-protected in-memory cache that's updated on every save. The hot request path (`PrivacyFilterPipeline.applyOutbound`) calls `snapshot()` directly without an actor hop.
- A test-only `setOverrideDirectory(_:)` redirects the config path to a sandbox so the test suite can't clobber the user's real `privacy-filter.json` between runs. `PrivacyFilterStorePersistenceTests` covers the round-trip and the override swap semantics.

---

## Limitations

- The classifier is **English-leaning**. Non-English names and addresses get lower confidence and are easier to miss. The regex layer is locale-agnostic for shape-based categories (email, URL, IBAN, AWS keys) but can't help with names.
- **No semantic redaction.** "My medical history" passes through unchanged because the model classifies tokens, not topics. Keep **When New Items Are Found** on **Ask me** so the review sheet shows you what was caught.
- **No cross-conversation memory of redactions.** Each session has its own `RedactionMap` keyed by `sessionId`; the same email in two different chats gets `[EMAIL_1]` in both, indexed independently. Replies referring to entities from another conversation arrive as raw `[EMAIL_1]` tokens the local map doesn't know how to resolve — the unscrubber logs and leaves them in place.
- **Local inference paths bypass the filter** by design — Apple Foundation Models route through `FoundationModelService`, local MLX models route through `MLXService`, and neither leaves your Mac. The pipeline only attaches to `RemoteProviderService`, so anything that doesn't go to a remote provider is never scrubbed (and doesn't need to be).
- **Multimodal / image content is NOT scanned.** `MessageScrubbing.appendScrubbableTexts` walks `content`, the text-typed entries of `contentParts`, every tool-call's argument JSON, and `reasoning_content`. Image URLs, inline base64 image data, and audio attachments are passed through untouched. PII captured in a screenshot or scan that the cloud model can OCR is therefore visible to the provider. Disable the filter or strip the attachment before sending if this matters.
- **Huge segments are split at `8 000` characters.** A pasted contract or transcript that exceeds this length is chunked before the classifier sees it. The detector still runs on every chunk, but each chunk is scored independently — long entities (e.g. a multi-line postal address) split across the chunk boundary may register as two partial matches instead of one. The cap exists to keep classifier latency and VRAM bounded.

---

## Multimodal Scanning (Design — not yet implemented)

> **Status:** design pass only. No outbound image/audio/video content is
> scanned today (see the Limitations bullet above). Shipping this is gated
> on a product decision (warn vs. strip vs. box-redact) and is intentionally
> NOT wired into the pipeline yet — adding a half-measure would risk the
> fail-closed contract for binary content.

### The gap

`MessageScrubbing.appendScrubbableTexts` only walks text: `content`, the
`.text` entries of `contentParts`, tool-call argument JSON, and
`reasoning_content`. Image parts (`MessageContentPart.imageUrl` — a `data:`
URL or an `http(s)` URL, surfaced via `ChatMessage.imageDataFromParts`),
audio, and video flow to the provider untouched. A cloud model can OCR a
pasted screenshot, so PII in an image is a real leak path the text filter
can't see.

### Reusable machinery (already on-device)

- **`ComputerUse/Perception/FrameScrubber.swift`** already does exactly the
  hard part for screenshots: Vision OCR → run the SAME `RegexEntityDetector`
  over the recognized text → paint opaque boxes over matched regions →
  return a `ScrubbedFrame` + `ScrubReport` (`textRegions`, `maskedRegions`,
  per-category counts). It supports `.pii` (mask only matches) and
  `.allText` (mask everything) modes.
- **`PrivacyFilterEngine.modelSpans(in:)`** is the seam for adding the
  model's NER categories (person / address / secret) on top of the regex
  layer over OCR'd text — best-effort, regex-only when the bundle isn't
  loaded.

### Product options (the decision to settle first)

| Option | Behavior | Pros | Cons |
| ------ | -------- | ---- | ---- |
| **Detect-and-warn** (recommended first step) | OCR each outbound image, run detection on the text, surface "this image appears to contain PII (N emails, 1 person…)" in the review sheet. User decides. | Non-destructive; no false-positive data loss; reuses the existing review sheet; matches the text path's "review before send" posture. | Doesn't remove the PII — the user must act (strip the attachment or send anyway). |
| **Box-redact** | Reuse `FrameScrubber` to paint boxes over matched regions and send the redacted image. | Strongest protection; image still useful to the model. | Destructive; OCR misses leak; alignment/UX work; no inbound "unscrub" (unlike text, a boxed image can't be restored). |
| **Strip** | Drop the image part entirely when PII is detected. | Simple; zero leak. | Most destructive; likely breaks the user's intent. |

### Recommended phased plan

1. **Phase A — detect-and-warn (opt-in).** Add an `aiImageScanEnabled`
   (or `scanImageContent`) config flag, default off. In
   `PrivacyFilterPipeline.applyOutbound`, when on, decode
   `ChatMessage.imageDataFromParts`, OCR via `FrameScrubber`'s recognizer,
   run `RegexEntityDetector` (+ `modelSpans` when AI detection is on), and
   attach a per-image `ScrubReport`-style summary to the review sheet as an
   advisory row. No bytes are modified; the user approves or cancels.
2. **Phase B — optional box-redact.** Behind its own toggle, let the user
   choose `.pii` box-redaction (reusing `FrameScrubber.scrub`) so the
   modified image replaces the original `contentParts` entry before send.

### Why it's gated

- **No inbound symmetry.** Text redaction round-trips via `RedactionMap` +
  `StreamingUnscrubber`; an image has no placeholder to restore, so
  box-redaction is one-way and must be a deliberate, well-understood choice.
- **Fail-closed cost.** Treating "couldn't OCR / model not loaded" as a hard
  block on every image-bearing send is a heavy default; detect-and-warn
  keeps the user in control without silently dropping content.
- **Latency.** OCR + per-region model passes are bounded in `FrameScrubber`
  (region cap) for screenshots; the chat path needs the same bound and a
  size guard before it runs on arbitrary pasted images.

Until the product decision lands, the text path's behavior is unchanged and
the limitation stays documented above and in the master-toggle copy.

---

## Troubleshooting

**Toggle resets to off after restart.** Fixed in the synchronous-save change. If it recurs, check that `~/.osaurus/config/privacy-filter.json` is writable (`-rw-r--r--`) and that `PrivacyFilterStore.setOverrideDirectory` isn't stuck on a leftover test path (only relevant if you're running Osaurus from a development build right after `swift test`).

**Review sheet appears but the send goes unscrubbed.** The sheet's Send button used to be wired through the `.approved` array but didn't always re-run the scrub when the user toggled individual entities off and then back on. Confirm by checking **Insights → Server Request** for placeholders. If you see raw PII in the wire body, file an issue with the request log — the `WireTransportProbe` capture is the smoking-gun evidence.

**"Privacy Filter is enabled but the on-device model isn't available."** You have **AI detection** on but the bundle isn't installed or failed to verify. Two fixes: (a) turn **AI Detection (On-Device Model)** off in **Privacy & Security → Privacy Filter** to fall back to the regex-only layer (no model needed), or (b) open **Local Models → Privacy Detection** and re-verify the model. If the verifier reports mismatches, the easiest path is to delete `~/.osaurus/aux-models/openai-privacy-filter-bf16-v1/` and re-install it from **Local Models → Privacy Detection**.

**Per-category leak block is too aggressive.** The post-scrub invariant re-scans for the same categories as detection, so if you've enabled `awsKey` as a preset and your prompt legitimately contains a string that matches the AWS-key heuristic but ISN'T a key, the send blocks. Disable the preset or refine its pattern via a custom rule with a tighter regex.

---

## Code Layout

| Module                                                                 | Role                                                                                       |
| ---------------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| `PrivacyFilter/Core/PrivacyFilterPipeline.swift`                       | Outbound scrub + inbound unscrub orchestration; typed errors                               |
| `PrivacyFilter/Core/PrivacyFilterEngine.swift`                         | Detection ensemble (regex + classifier) over a message history                              |
| `PrivacyFilter/Core/RegexEntityDetector.swift`                         | Built-in + preset + user regex detection                                                   |
| `PrivacyFilter/Core/SpokenNumberDetector.swift`                        | Numbers read out as digit words, judged by the same rules                                  |
| `PrivacyFilter/Core/PrivacyRulePresets.swift`                          | Ship-list of opt-in preset rules                                                           |
| `PrivacyFilter/Core/Placeholder.swift`                                 | `EntityCategory` + `[CATEGORY_N]` wire format                                              |
| `PrivacyFilter/Core/RedactionMap.swift`                                | Per-conversation intern of `original → placeholder`                                        |
| `PrivacyFilter/Core/CodeBlockMasker.swift`                             | Skip-code-blocks logic for the `skipCodeBlocks` config                                      |
| `PrivacyFilter/Core/StreamingUnscrubber.swift`                         | Splices into the inbound stream and replaces placeholders on the fly                       |
| `PrivacyFilter/Store/SessionRedactionStore.swift`                      | Per-session `RedactionMap` cache (actor) + auto-approve session set                        |
| `PrivacyFilter/Core/PrivacyReviewService.swift`                        | Modal review presenter registry + `.canceled` continuation contract                         |
| `PrivacyFilter/Model/PrivacyFilterModelBundle.swift`                   | On-disk bundle layout + SHA-256 verifier                                                    |
| `PrivacyFilter/Model/PrivacyFilterModelDownloader.swift`               | Hugging Face streaming download + manifest synthesis                                         |
| `PrivacyFilter/Store/PrivacyFilterConfiguration.swift`                 | Persisted user settings model (`Codable`, hand-rolled decoder)                              |
| `PrivacyFilter/Store/PrivacyFilterStore.swift`                         | JSON-on-disk persistence + lock-protected in-memory snapshot                                |
| `PrivacyFilter/Views/PrivacyView.swift`                                | Settings UI (4 sub-tabs always rendered; AI-detection toggle; Rules-tab dry-run tester; install hero inside Model tab) |
| `PrivacyFilter/Views/RedactionReviewSheet.swift`                       | Modal review sheet with scrubbed preview + hover-reveal                                     |
| `PrivacyFilter/Views/RedactionPreviewBuilder.swift`                    | Pure helper that turns `(original, placeholder)` pairs into scrubbed text + highlight map  |
| `PrivacyFilter/Views/RedactionPreviewTextView.swift`                   | `NSViewRepresentable` wrapper that reuses the chat's highlighter inside the review sheet  |
| `PrivacyFilter/Views/PrivacyCustomRuleEditor.swift`                    | Custom-rule editor sheet — Simple (no-regex builder) / Regex modes, case toggle, custom label, live test panel |
| `PrivacyFilter/Vendor/PrivacyFilterKit/`                               | Vendored detection kit (BIOES decoder, Viterbi calibration, label vocabulary)              |
| `Views/Chat/RedactionHighlighter.swift`                                | Walks `NSTextStorage` and applies underline + accent to placeholder ranges                  |
| `Views/Chat/RedactionHoverController.swift`                            | Hover tracking + `NSPopover` tooltip with direction-aware copy                              |
| `Services/Provider/WireTransportProbe.swift`                           | Captures post-scrub HTTP body + pre-unscrub stream for Insights verification                |
| `Tests/PrivacyFilter/PrivacyFilterStorePersistenceTests.swift`         | Regression coverage for the toggle-resets-on-quit bug                                       |
| `Tests/PrivacyFilter/PrivacyReviewServiceTests.swift`                  | Cancel + presenter-token + always-approve contracts                                         |
| `Tests/PrivacyFilter/PrivacyFilterPipelineCancelTests.swift`           | `.reviewCanceled` propagation contract                                                      |
| `Tests/PrivacyFilter/RedactionReviewContextTests.swift`                | `RedactionPreviewBuilder` substitution / dedup / ordering                                   |
| `Tests/PrivacyFilter/DecouplingAndBuilderTests.swift`                  | Regex-only path (`useModel: false`), `RuleBuilder.compile()`, per-rule case flag, custom-label minting + unscrub round-trip |
| `Tests/PrivacyFilter/PrivacyRuleConfigTests.swift`                     | `safeCompile`, `EffectiveRuleSet`, config/rule `Codable` round-trip + legacy decode defaults |
| `Tests/Chat/PrivacyHighlightAccumulatorTests.swift`                    | Chat-side highlight accumulator (FIFO cap, dedup, empty-original skip)                      |
| `Tests/Provider/WireTransportProbeTests.swift`                         | Probe lifecycle, task-local propagation, no-leak across requests                            |

---

## Related Docs

- [Memory](MEMORY.md) — what Osaurus *keeps* about your conversations (orthogonal to what gets scrubbed on send)
- [Remote Providers](REMOTE_PROVIDERS.md) — provider configuration; per-provider overrides in Privacy live alongside provider records
- [Osaurus Router](OSAURUS_ROUTER.md) — the router provider, including per-model privacy levels
- [Developer Tools](DEVELOPER_TOOLS.md) — Insights surface used to verify wire-level redaction
- [Activity Log](ACTIVITY_LOG.md) — What the Insights log records, how it is chained, and how bodies are clipped and credential-redacted before storage
- [Localization](LOCALIZATION.md) — adding new languages for the Privacy settings and review sheet
- [Security](SECURITY.md) — how to report a privacy bug responsibly
