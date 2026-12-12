//
//  AgentLoopTools.swift
//  osaurus
//
//  The three tools that drive the unified Chat agent loop:
//
//    - `todo(markdown)`    — write/replace the session's task checklist
//    - `complete(summary)` — finish the task with a one-paragraph summary
//    - `clarify(question)` — pause and wait for the user
//
//  Each has a single required field — smallest schema small local models
//  can reliably call, while remaining expressive enough for frontier ones.
//
//  These are normal `OsaurusTool`s. They execute through `ToolRegistry`
//  like any other tool; the chat layer (`ChatView`'s post-execute branch)
//  then inspects the tool name and result to drive the inline UI: mirror
//  `todo` into `AgentTodoStore`, end the loop on `complete`, pause for
//  input on `clarify`. HTTP-API callers see the raw result strings (no
//  inline UI) — that divergence is intentional and documented.
//

import Foundation

// MARK: - todo

/// Replace the session's task checklist. Markdown body, full-list replace.
/// Each call rewrites the entire list (no merging) so the model can fix
/// mistakes and reorder freely.
public final class TodoTool: OsaurusTool, @unchecked Sendable {
    public let name = "todo"
    public let description =
        "Write or replace the OPTIONAL task checklist for multi-step work (3+ steps). The "
        + "checklist records progress but never decides whether the turn stays open. Create it "
        + "before starting, then re-send it only after a task or checkbox actually changes. "
        + "Every item is a line "
        + "starting with `- [ ]` (pending) or `- [x]` (done); each call replaces the entire "
        + "list. Do not repeat an unchanged checklist or mark verification done before running "
        + "it. Before the final answer, if task status changed since the last call, re-send the "
        + "full checklist once with every actually finished item checked through this tool, not "
        + "as prose. Then answer the user exactly once and stop even if an item remains "
        + "unchecked. Skip Todo for a direct question or single-step task."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "markdown": .object([
                "type": .string("string"),
                "description": .string(
                    "Markdown checklist. Example: \"- [x] Read existing config\\n- [ ] Add new field\\n- [ ] Test\"."
                ),
            ])
        ]),
        "required": .array([.string("markdown")]),
    ])

    public init() {}

    public func execute(argumentsJSON: String) async throws -> String {
        guard let sessionId = ChatExecutionContext.currentSessionId,
            !sessionId.isEmpty
        else {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "No active session — `todo` is only valid inside a chat conversation.",
                tool: name,
                retryable: false
            )
        }
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let mdReq = requireString(
            args,
            "markdown",
            expected: "markdown checklist; each item starts with `- [ ]` or `- [x]`",
            tool: name
        )
        guard case .value(let raw) = mdReq else { return mdReq.failureEnvelope ?? "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "`markdown` must be a non-empty checklist.",
                field: "markdown",
                expected: "non-empty markdown checklist",
                tool: name
            )
        }

        // Zero parseable checkboxes is a CONTRACT failure, not a soft
        // warning. The old success-with-warning path let a `- item` list
        // (no `[ ]`) through silently: the store then held 0 items, the
        // todo-staleness nudge could never arm (pending == 0), the UI block
        // showed nothing, and mark-as-you-go discipline was structurally
        // impossible for the rest of the run (observed live: a model did
        // every step of a multi-file refactor correctly but its checkbox-less
        // list meant no progress could ever be recorded). Reject with the
        // exact syntax so the immediate retry lands.
        let parsed = AgentTodo.parse(trimmed)
        if parsed.totalCount == 0 {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "No checklist items found. Every item must be a line starting "
                    + "with `- [ ]` (pending) or `- [x]` (done) — e.g. "
                    + "\"- [x] Read config\\n- [ ] Add field\\n- [ ] Test\". "
                    + "Re-send the full list in that format.",
                field: "markdown",
                expected: "markdown checklist with `- [ ]` / `- [x]` items",
                tool: name
            )
        }
        let update = await AgentTodoStore.shared.setTodoIfChanged(
            markdown: trimmed,
            for: sessionId
        )
        // The checklist is visible for the whole session, but completion
        // semantics are scoped to this logical run. Mark even an unchanged
        // valid checklist: explicitly re-sending it this turn makes it the
        // current run's task state.
        ChatExecutionContext.agentTodoRunScope?.markTodoWritten()
        let stored = update.todo
        // Did anything actually run since the last checklist write? Newly
        // checked items with no intervening tool call are the model marking
        // work it only described. The write is still accepted — a list can be
        // legitimately re-scoped, and refusing it would strand the run with no
        // way to correct the list — but the reply must not launder the claim
        // into a fact the model can quote back at itself later.
        //
        // Requires a PRE-EXISTING checklist: the first list of a session may
        // legitimately arrive with items already checked (planning steps, work
        // done before the list existed), and there is no earlier count to
        // compare it against.
        let didToolWork =
            ChatExecutionContext.agentTodoRunScope?.consumeToolWorkSinceLastTodo() ?? true
        let previousDoneCount = update.previousDoneCount
        let unverifiedCompletions =
            update.changed && !didToolWork
            && (previousDoneCount.map { stored.doneCount > $0 } ?? false)
        if !update.changed {
            return ToolEnvelope.success(
                tool: name,
                text:
                    "Todo unchanged: \(stored.doneCount)/\(stored.totalCount) complete. "
                    + "Do not call `todo` again until a task or checkbox changes. Execute the "
                    + "next concrete pending action now. Before the final answer, send one last "
                    + "tool update only if status changed; never print the checklist as prose. "
                    + "Then answer the user once and stop."
            )
        }
        if unverifiedCompletions {
            let newlyChecked = stored.doneCount - (previousDoneCount ?? 0)
            return ToolEnvelope.success(
                tool: name,
                text:
                    "Todo recorded, but NOT verified: you checked off \(newlyChecked) more "
                    + "item(s) and no tool has run since your last checklist. Checking a box "
                    + "does not do the work and this reply is not evidence that it happened — "
                    + "do not cite it later as proof. If those items really are done, run the "
                    + "tool that proves it (read back the file, list the directory, re-run the "
                    + "search) before relying on them; if they are not done, uncheck them and "
                    + "do the work now."
            )
        }
        if stored.doneCount == stored.totalCount {
            return ToolEnvelope.success(
                tool: name,
                text:
                    "Todo updated: \(stored.doneCount)/\(stored.totalCount) complete. "
                    + "All checklist items are done — finish cleanly now (call `complete` if the "
                    + "user explicitly asked you to mark the task complete; otherwise answer the "
                    + "user once and stop; never print the checklist as prose)."
            )
        }
        return ToolEnvelope.success(
            tool: name,
            text:
                "Todo updated: \(stored.doneCount)/\(stored.totalCount) complete. "
                + "Continue with the next concrete pending action. Re-send the full checklist "
                + "only after its status changes. Before the final answer, send one last tool "
                + "update if status changed, with every actually finished item checked; never "
                + "print the checklist as prose. Then answer once and stop; Todo never keeps "
                + "the turn open."
        )
    }
}

// MARK: - complete

/// End the current task with a single-summary contract. The chat engine
/// intercepts this call, ends the loop, and surfaces the summary to the UI.
public final class CompleteTool: OsaurusTool, @unchecked Sendable {
    public let name = "complete"
    static let staleSessionTodoReason = "stale_session_todo"
    public let description =
        "OPTIONAL closure for a multi-step task tracked with `todo`: call it when the user "
        + "explicitly asks you to mark the task complete, or when tracked work is honestly "
        + "blocked and cannot be finished. Otherwise a successful task does not need this tool: "
        + "mark every todo item checked, answer the user normally, and stop. When called, "
        + "the summary must state WHAT was done, HOW it was verified, and what remains if blocked. "
        + "Invoke this through the structured tool protocol only, never by typing `complete(...)` "
        + "into the answer, and never alongside another tool call. Vague summaries (`done`, `looks "
        + "good`, `complete`) are rejected."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "summary": .object([
                "type": .string("string"),
                "description": .string(
                    "What you did + how you verified, in one paragraph (≥30 chars of meaningful prose). Example: \"Added /health route in app.py; verified with `curl localhost:8080/health` returning 200.\""
                ),
            ])
        ]),
        "required": .array([.string("summary")]),
    ])

    public init() {}

    public func execute(argumentsJSON: String) async throws -> String {
        // Validation runs here so the runtime rejection has a useful message
        // even if the chat layer's post-execute intercept didn't fire
        // (e.g. when called from a bare HTTP API request).
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let summaryReq = requireString(
            args,
            "summary",
            expected: "≥30 chars describing what you did and how you verified it",
            tool: name
        )
        guard case .value(let summary) = summaryReq else { return summaryReq.failureEnvelope ?? "" }

        if let validation = Self.validate(summary: summary) {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: validation,
                field: "summary",
                expected: "≥30 chars of meaningful prose; not a placeholder",
                tool: name
            )
        }

        // A session Todo is intentionally persistent UI state. It is not
        // permission for an unrelated later turn to close as BLOCKED. A
        // canonical run that did not write Todo may still use `complete` as a
        // structured final answer (small local models commonly do this even
        // when the prompt asks for plain prose); in that case ignore any stale
        // session checklist and close as completed. Only a Todo explicitly
        // written in this run may turn completion into a blocked outcome.
        // Bare/direct tool callers do not publish a run scope and retain their
        // historical session-checklist behavior.
        let shouldInspectSessionTodo =
            ChatExecutionContext.agentTodoRunScope?.hasCurrentRunTodo ?? true

        // Pending items mean this is an honest blocked terminal, not success.
        // The canonical loop separately requires a fresh Todo update after
        // the latest action before this tool may execute. Keep the remaining
        // items visible and return typed outcome data so headless/API callers
        // receive the same truth as Chat's blocked completion banner.
        if shouldInspectSessionTodo,
            let sessionId = ChatExecutionContext.currentSessionId, !sessionId.isEmpty,
            let todo = await AgentTodoStore.shared.todo(for: sessionId)
        {
            let pending = todo.totalCount - todo.doneCount
            if pending > 0 {
                return ToolEnvelope.success(
                    tool: name,
                    result: [
                        "text": "Tracked task closed with \(pending) todo item"
                            + (pending == 1 ? "" : "s") + " still pending.",
                        "outcome": "blocked",
                        "pending_todo_items": pending,
                    ],
                    warnings: [
                        "the task is incomplete; the remaining todo item"
                            + (pending == 1 ? " is" : "s are") + " still unchecked"
                    ]
                )
            }
        }
        return ToolEnvelope.success(
            tool: name,
            result: [
                "text": "Task completed.",
                "outcome": "completed",
                "pending_todo_items": 0,
            ]
        )
    }

    /// Returns nil when the summary is acceptable, or a human-readable
    /// reason string otherwise. Exposed at module visibility so the chat
    /// engine intercept can run the same gate before ending the loop.
    public static func validate(summary: String) -> String? {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 30 {
            return
                "`summary` is too short (\(trimmed.count) chars). Describe both what you did and how you verified it — about 30 characters of meaningful prose at minimum."
        }
        let normalised = trimmed.lowercased()
        let placeholders: Set<String> = [
            "done.", "done", "complete.", "complete", "completed.", "completed",
            "ok.", "ok", "okay.", "okay", "looks good.", "looks good",
            "all good.", "all good", "fine.", "fine", "finished.", "finished",
        ]
        if placeholders.contains(normalised) {
            return
                "`summary` looks like a placeholder. Describe the concrete work and the concrete verification step (a command, a file, a URL)."
        }
        return nil
    }

    /// Pull the trimmed `summary` out of a `complete(...)` call's JSON
    /// arguments. Returns nil when the JSON is malformed or the summary
    /// is empty; callers fall back to the raw tool result string. Shared
    /// by the chat-surface intercept and the eval harness so the parsed
    /// completion text is identical on every surface.
    public static func parseSummary(from argumentsJSON: String) -> String? {
        guard let data = argumentsJSON.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let summary = dict["summary"] as? String
        else { return nil }
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - clarify

/// Structured payload for a `clarify` call. Built from the JSON
/// arguments via `ClarifyTool.parse`. The chat engine uses this to
/// drive the inline prompt UI: free-form questions render with an
/// embedded text field; questions with `options` render as clickable
/// chips so the user can answer with one tap.
public struct ClarifyPayload: Sendable, Equatable {
    public let question: String
    public let options: [String]
    public let allowMultiple: Bool

    public init(question: String, options: [String] = [], allowMultiple: Bool = false) {
        self.question = question
        self.options = options
        self.allowMultiple = allowMultiple
    }
}

/// Maximum number of options accepted on a single clarify call. Kept
/// small so the chip strip never overflows the card horizontally; if
/// the model needs more than this it should ask follow-up questions
/// instead of offering a wall of choices.
private let kMaxClarifyOptions = 6

/// Per-option character cap. Long labels collapse the chip layout and
/// usually mean the model is dumping prose into the option slot.
private let kMaxClarifyOptionLength = 80

/// Pause the agent loop and ask the user a critical question. The chat
/// engine intercepts this, surfaces the question as an inline assistant
/// bubble, and the user's next input becomes the answer. The model
/// resumes from there.
public final class ClarifyTool: OsaurusTool, @unchecked Sendable {
    public let name = "clarify"
    public let description =
        "Ask the user a single critical question ONLY when the request itself is genuinely "
        + "under-specified or ambiguous — e.g. multiple matching files/targets for an edit or "
        + "delete, or contradictory requirements where guessing wrong would change the result. "
        + "When you must ask the user to choose or confirm before acting, call this tool instead "
        + "of asking in plain text. Never use `clarify` merely to report that a requested file or "
        + "data is missing — answer directly in plain text when data does not exist. A fully "
        + "specified task, even a large multi-step one, is NOT ambiguous: plan it and start. The "
        + "conversation pauses; the user's next message becomes your answer. For minor preferences "
        + "or recoverable choices, pick a sensible default and proceed instead of pausing. When "
        + "the answer is one of a finite set (≤6 short choices), pass them as `options` so the "
        + "user can pick with a tap instead of typing — e.g. `options: [\"Postgres\", \"SQLite\"]`. "
        + "Set `allowMultiple` to true only when the user genuinely needs to pick more than one "
        + "(e.g. \"which platforms?\")."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "question": .object([
                "type": .string("string"),
                "description": .string(
                    "The concrete decision to ask (\"Use Postgres or SQLite?\") — not open-ended \"what would you like?\" style."
                ),
            ]),
            "options": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "description": .string(
                    "≤6 short answer choices (≤80 chars each), shown as one-tap buttons; omit for free-form answers."
                ),
            ]),
            "allowMultiple": .object([
                "type": .string("boolean"),
                "description": .string(
                    "Allow picking more than one option. Defaults to false."
                ),
            ]),
        ]),
        "required": .array([.string("question")]),
    ])

    public init() {}

    public func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let qReq = requireString(
            args,
            "question",
            expected: "single concrete question (e.g. `Use Postgres or SQLite?`)",
            tool: name
        )
        guard case .value(let raw) = qReq else { return qReq.failureEnvelope ?? "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "`question` must be a non-empty string.",
                field: "question",
                expected: "non-empty question string",
                tool: name
            )
        }

        // `options` is optional. When present we validate count, length,
        // and dedupe so a sloppy model doesn't blow up the chip layout
        // or surface "Yes" twice with different cases. The validation
        // gate runs in the tool — not just the UI — so HTTP-API callers
        // see the same error envelope local UI users would.
        if let raw = args["options"], !(raw is NSNull) {
            guard let arr = ArgumentCoercion.stringArray(raw) else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message:
                        "`options` must be an array of strings, got \(type(of: raw)). "
                        + "Pass e.g. `[\"Yes\", \"No\"]`.",
                    field: "options",
                    expected: "array of short string choices",
                    tool: name
                )
            }
            let cleaned = Self.normalizeOptions(arr)
            if cleaned.count > kMaxClarifyOptions {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message:
                        "`options` is capped at \(kMaxClarifyOptions) entries (got \(cleaned.count)). "
                        + "Drop low-value choices or break the question into a follow-up.",
                    field: "options",
                    expected: "≤\(kMaxClarifyOptions) short string choices",
                    tool: name
                )
            }
            for opt in cleaned where opt.count > kMaxClarifyOptionLength {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message:
                        "Option `\(opt.prefix(40))…` is \(opt.count) chars (>\(kMaxClarifyOptionLength)). "
                        + "Use short labels — put longer detail in `question`.",
                    field: "options",
                    expected: "each option ≤\(kMaxClarifyOptionLength) chars",
                    tool: name
                )
            }
        }

        return ToolEnvelope.success(tool: name, text: "Awaiting user response.")
    }

    /// Trim, drop empties, dedupe (case-insensitive, keeping first
    /// occurrence's casing). Pure helper — exposed so the chat
    /// intercept can reuse the exact same normalization without
    /// re-running validation.
    public static func normalizeOptions(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for opt in raw {
            let trimmed = opt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    /// Parse a `clarify` call's JSON arguments into a structured
    /// payload. Returns nil when the question is missing or empty;
    /// callers fall back to skipping the inline UI in that case (the
    /// tool's own validation already returned an error envelope to the
    /// model).
    public static func parse(argumentsJSON: String) -> ClarifyPayload? {
        guard let data = argumentsJSON.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        guard let questionRaw = dict["question"] as? String else { return nil }
        let question = questionRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return nil }

        let options: [String]
        if let raw = dict["options"], !(raw is NSNull),
            let arr = ArgumentCoercion.stringArray(raw)
        {
            // Cap defensively even if the tool already validated — the
            // intercept sees pre-validated args, but tests and other
            // call sites might not.
            let cleaned = Self.normalizeOptions(arr)
            options = Array(cleaned.prefix(kMaxClarifyOptions))
        } else {
            options = []
        }

        let allowMultiple = ArgumentCoercion.bool(dict["allowMultiple"]) ?? false
        return ClarifyPayload(
            question: question,
            options: options,
            // `allowMultiple` only makes sense when there are options to
            // multi-select; collapse it to false otherwise so callers
            // don't have to guard.
            allowMultiple: options.isEmpty ? false : allowMultiple
        )
    }
}

// MARK: - speak

/// Speak text aloud via the configured TTS engine. Fire-and-forget: returns the moment
/// playback starts. The row spinner clears when audio drains.
public final class SpeakTool: OsaurusTool, @unchecked Sendable {
    public let name = "speak"
    public let description =
        "Read text aloud using the local text-to-speech engine. Use ONLY when the user explicitly "
        + "asks to hear the response (`read this aloud`, `dictate this`, `speak`). Pass the exact "
        + "prose to vocalize as plain text — no markdown, no code fences, no tool noise. Playback "
        + "runs in the background; the user sees a spinner on the call until audio finishes."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "text": .object([
                "type": .string("string"),
                "description": .string(
                    "Plain prose to speak aloud. Strip markdown/code; keep it conversational."
                ),
            ])
        ]),
        "required": .array([.string("text")]),
    ])

    public init() {}

    public func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let textReq = requireString(
            args,
            "text",
            expected: "non-empty plain prose to speak",
            tool: name
        )
        guard case .value(let raw) = textReq else { return textReq.failureEnvelope ?? "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "`text` must be a non-empty string.",
                field: "text",
                expected: "non-empty plain prose",
                tool: name
            )
        }

        // Respect the user's master TTS toggle.
        let enabled = await MainActor.run { TTSConfigurationStore.load().enabled }
        guard enabled else {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message:
                    "Text-to-speech is disabled in settings. Tell the user to enable it under "
                    + "Settings → Voice → Text to Speech if they want spoken responses.",
                tool: name,
                retryable: false
            )
        }

        // Outside chat (HTTP API), fall back to fresh ids — playback
        // still works, just without the bubble/row UI binding.
        let messageId = ChatExecutionContext.currentAssistantTurnId ?? UUID()
        let callId = ChatExecutionContext.currentToolCallId ?? UUID().uuidString
        let agentId = ChatExecutionContext.currentAgentId

        do {
            try await MainActor.run {
                let agentVoice = agentId.flatMap { AgentManager.shared.agent(for: $0)?.ttsVoice }
                try TTSService.shared.startToolPlayback(
                    text: trimmed,
                    messageId: messageId,
                    callId: callId,
                    voiceOverride: agentVoice
                )
            }
        } catch TTSPlaybackError.modelNotReady {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message:
                    "TTS model isn't loaded. User was prompted to download it — retry "
                    + "once ready, or fall back to a text response.",
                tool: name,
                retryable: true
            )
        } catch {
            return ToolEnvelope.fromError(error, tool: name)
        }

        // Past-tense label — the spinner conveys in-progress state.
        return ToolEnvelope.success(tool: name, text: "Read aloud.")
    }

    /// Extract the trimmed `text` field. Returns nil when missing or
    /// empty. Pure helper for tests.
    public static func parse(argumentsJSON: String) -> String? {
        guard let data = argumentsJSON.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let raw = dict["text"] as? String
        else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
