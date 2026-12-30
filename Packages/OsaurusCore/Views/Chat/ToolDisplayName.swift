//
//  ToolDisplayName.swift
//  osaurus
//
//  Maps technical tool names (`db_insert`, `sandbox_exec`, …) to friendly
//  labels for the tool chip so non-technical users read natural phrases instead
//  of `db_insert`. Two tenses: present-continuous while the call is running
//  ("Inserting into the database") and past once it has completed ("Inserted
//  into the database"). The raw technical name is still shown when expanded.
//
//  Built-in tools get curated phrasing; anything dynamic (plugin / MCP /
//  folder / sandbox-registered tools that aren't in the table) falls back to a
//  generic snake_case → "Snake case" humanizer (same text for both tenses).
//

import Foundation
import os

/// Names for the workflows a `run_workflow` call can name by id (an ask
/// button's installed or prepared workflow), readable from any thread so
/// tool titles never show a raw id.
enum WorkflowCallNames {
    private static let installed = OSAllocatedUnfairLock<[UUID: String]>(initialState: [:])
    private static let prepared = OSAllocatedUnfairLock<[UUID: String]>(initialState: [:])

    static func setInstalled(_ workflows: [InstalledWorkflow]) {
        let names = Dictionary(workflows.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        installed.withLock { $0 = names }
    }

    static func setPrepared(_ templates: [Template]) {
        let names = Dictionary(templates.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        prepared.withLock { $0 = names }
    }

    static func name(for id: UUID) -> String? {
        installed.withLock { $0[id] } ?? prepared.withLock { $0[id] }
    }
}

enum ToolDisplayName {

    /// Placeholder `pendingToolName` used while a local-MLX tool call is still
    /// being generated and its parsed name isn't known yet (the engine buffers
    /// the whole envelope, then emits the name once it closes). Prefixed with an
    /// invisible separator so it can never collide with a real tool name, and it
    /// is display-only — the committed name overwrites it before the call is
    /// ever executed. See `ChatView`'s tool-call-progress branch.
    static let pendingToolSentinel = "\u{2063}osaurus.pendingToolCall"

    /// Display-only row in a teammate's agent run while a tool waits on the
    /// agent's owner (`osaurus_owner_approval`). Arguments carry
    /// `{"owner": "@x", "tool": "web_fetch", "phase": "…"}`.
    static let ownerApprovalRowName = "\u{2063}osaurus.ownerApproval"

    private static func ownerApprovalLabel(running: Bool, arguments: String?, failed: Bool) -> String {
        let fields =
            arguments.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
        let owner = fields["owner"] ?? L("the owner")
        let tool = fields["tool"] ?? L("a tool")
        if running { return L("Waiting for \(owner) to allow \(tool)") }
        switch fields["phase"] {
        case "timed_out": return L("\(owner) didn't answer in time for \(tool)")
        case "denied": return L("\(owner) denied \(tool)")
        default: return failed ? L("\(owner) denied \(tool)") : L("\(owner) allowed \(tool)")
        }
    }

    /// Present-continuous + past phrasings for one tool.
    private struct ToolLabel {
        let running: String  // e.g. "Inserting into the database"
        let done: String  // e.g. "Inserted into the database"

        init(_ running: String, _ done: String) {
            self.running = running
            self.done = done
        }

        func text(running isRunning: Bool) -> String {
            isRunning ? running : done
        }
    }

    /// Compact size for the in-flight tool-call envelope. Deliberately coarse:
    /// this is a liveness signal, not a measurement, and a jittering byte count
    /// reads as noise.
    static func formattedByteCount(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024)
    }

    /// Friendly label for the chip. `running` selects present-continuous
    /// ("Inserting…") vs past ("Inserted…"). Falls back to a humanized form of
    /// `rawName` for tools without a curated entry.
    ///
    /// `arguments` (the raw tool-call JSON) lets search-style tools hoist their
    /// query into the title — "Searching “foo”" / "Searched for “foo”" — so a
    /// column of otherwise identical "Search" rows stays distinguishable.
    static func friendly(
        for rawName: String,
        running: Bool,
        arguments: String? = nil,
        failed: Bool = false,
        pendingBytes: Int = 0
    ) -> String {
        if rawName == ownerApprovalRowName {
            return ownerApprovalLabel(running: running, arguments: arguments, failed: failed)
        }
        if rawName == pendingToolSentinel {
            // A call is being written but hasn't closed, so the tool isn't known
            // yet. Present-continuous only — it always resolves to the real name.
            //
            // Show how much envelope has arrived. The DSML parser buffers a
            // canonical tool-call envelope until its closing tag (it does not
            // override `isValidPartialContent`, deliberately — a strict partial
            // check breaks the malformed-envelope quarantine), so a model
            // writing a whole HTML file emits nothing renderable for minutes.
            // A static label makes that indistinguishable from a hang; a
            // growing byte count proves the stream is alive.
            guard pendingBytes > 0 else { return L("Preparing tool call") }
            return String(
                format: L("Preparing tool call (%@)"),
                formattedByteCount(pendingBytes))
        }
        // A completed call whose result was an error must not read as success:
        // the past tense ("Wrote a file") would contradict the red error node
        // when e.g. `file_write` returns `ok:false`. Name the tool and mark the
        // failure instead. Only applies once the call has completed.
        if failed, !running {
            let named = WorkflowToolCall.isWorkflowCall(rawName) ? workflowName(rawName, arguments: arguments) : nil
            return String(format: L("Failed: %@"), named ?? humanize(rawName))
        }
        if isSearchTool(rawName) {
            return searchLabel(rawName, running: running, arguments: arguments)
        }
        if rawName == "image" {
            return imageLabel(running: running, arguments: arguments)
        }
        // Osaurus self-configuration tools are action-multiplexed; peek at the
        // `action` argument so the chip says what actually happened
        // ("Applying configuration" vs a generic "Osaurus config").
        if rawName == "osaurus_config" {
            return configLabel(running: running, arguments: arguments)
        }
        if rawName == "osaurus_inspect" {
            return inspectLabel(running: running, arguments: arguments)
        }
        if WorkflowToolCall.isWorkflowCall(rawName) {
            return workflowLabel(rawName, running: running, arguments: arguments)
        }
        // Other subagent tools (spawn, computer_use) take their
        // chip label from the capability registry (SSOT) so the chip and the
        // live-feed header always read the same word.
        if let label = SubagentCapabilityRegistry.displayLabel(forToolName: rawName) {
            return label
        }
        if let label = curated[rawName] {
            return label.text(running: running)
        }
        // Uncurated sandbox tools (e.g. dynamically registered plugins) still
        // get the "in sandbox" suffix for context.
        if rawName.hasPrefix("sandbox_") {
            return humanize(String(rawName.dropFirst("sandbox_".count))) + L(" in sandbox")
        }
        return humanize(rawName)
    }

    /// Tools whose approval title is read from their `command` argument.
    static let shellToolNames: Set<String> = ["shell_run", "sandbox_exec"]

    /// Imperative phrasing for the approval sheet's title ("Run a Python
    /// script", "Write a file"). `curated` is false for
    /// the humanized fallback, so the sheet knows the title alone may not
    /// say what the tool does.
    static func approvalTitle(for rawName: String, arguments: String?) -> (title: String, curated: Bool) {
        if shellToolNames.contains(rawName) {
            let command = stringArgument("command", from: arguments) ?? ""
            switch ShellCommandRiskScanner.action(for: command) {
            case .installPythonPackages: return (L("Install Python packages"), true)
            case .installNodePackages: return (L("Install Node packages"), true)
            case .installSystemPackages: return (L("Install system packages"), true)
            case .runPythonScript: return (L("Run a Python script"), true)
            case .runPythonCode: return (L("Run Python code"), true)
            case .runNodeScript: return (L("Run a Node script"), true)
            case .shellCommand: return (L("Run a shell command"), true)
            }
        }
        if rawName == "image" {
            return (imageHasSourcePaths(arguments) ? L("Edit an image") : L("Generate an image"), true)
        }
        if rawName == SkillAddTool.toolName {
            guard let skill = stringArgument("skill", from: arguments) else { return (L("Add a skill"), true) }
            return (L("Add the skill “\(skill)”"), true)
        }
        if let title = approvalTitles[rawName] { return (title, true) }
        return (humanize(rawName), false)
    }

    private static func stringArgument(_ key: String, from arguments: String?) -> String? {
        guard let arguments,
            let data = arguments.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json[key] as? String
    }

    /// Approval titles for built-in tools that commonly ask first.
    private static let approvalTitles: [String: String] = [
        "file_write": L("Write a file"),
        "file_edit": L("Edit a file"),
        "file_copy": L("Copy a file"),
        "sandbox_write_file": L("Write a file in the sandbox"),
        "sandbox_edit_file": L("Edit a file in the sandbox"),
        "sandbox_install": L("Install packages in the sandbox"),
        "sandbox_process": L("Manage a process in the sandbox"),
        "sandbox_plugin_register": L("Register a plugin in the sandbox"),
        "sandbox_secret_set": L("Save a secret in the sandbox"),
        "git_commit": L("Commit changes"),
        "redact_file": L("Redact personal information"),
        "db_execute": L("Run a database command"),
        "db_delete": L("Delete from the database"),
        "db_drop_view": L("Remove a database view"),
        "db_restore": L("Restore the database"),
        "db_migrate": L("Migrate the database"),
        "write_knowledge": L("Update a knowledge collection"),
        "delete_knowledge": L("Delete knowledge documents"),
        "notify": L("Send a notification"),
        "speak": L("Speak aloud"),
        "spawn": L("Hand a task to another agent"),
        "spawn_agent": L("Hand a task to another agent"),
        "spawn_workspace": L("Hand a task to a teammate's agent"),
        "video": L("Generate a video"),
    ]

    /// Whether `rawName` is a search tool whose title should embed its query.
    static func isSearchTool(_ rawName: String) -> Bool {
        rawName == "search" || rawName == "web_search" || rawName == "search_and_extract"
    }

    /// The single `image` tool both generates and edits; show the right verb by
    /// peeking at whether `source_paths` was provided (edit mode).
    private static func imageLabel(running: Bool, arguments: String?) -> String {
        let isEdit = imageHasSourcePaths(arguments)
        if isEdit {
            return running ? L("Editing the image") : L("Edited the image")
        }
        return running ? L("Generating an image") : L("Generated an image")
    }

    private static func imageHasSourcePaths(_ arguments: String?) -> Bool {
        guard let arguments,
            let data = arguments.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let paths = ArgumentCoercion.stringArray(json["source_paths"])
        else { return false }
        return paths.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Action-aware label for `osaurus_config` (schema / export / plan /
    /// apply / templates).
    private static func configLabel(running: Bool, arguments: String?) -> String {
        switch actionArgument(from: arguments) {
        case "schema":
            return running ? L("Reading the config schema") : L("Read the config schema")
        case "export":
            return running ? L("Exporting Osaurus configuration") : L("Exported Osaurus configuration")
        case "plan":
            return running ? L("Planning configuration changes") : L("Planned configuration changes")
        case "apply":
            return running ? L("Applying configuration changes") : L("Applied configuration changes")
        case "templates":
            return running ? L("Reading config templates") : L("Read config templates")
        case "workflows":
            return running ? L("Listing workflows") : L("Listed workflows")
        default:
            return running ? L("Configuring Osaurus") : L("Configured Osaurus")
        }
    }

    /// "Running Client Intake" for `run_workflow` (its `workflow` argument)
    /// and `workflow_<slug>` (the slug).
    private static func workflowLabel(_ rawName: String, running: Bool, arguments: String?) -> String {
        guard let named = workflowName(rawName, arguments: arguments) else {
            return running ? L("Running a workflow") : L("Ran a workflow")
        }
        return String(format: running ? L("Running %@") : L("Ran %@"), named)
    }

    /// The workflow a call runs, by name. A `workflow` argument that is an
    /// id resolves to that workflow's name, or to nothing when it is unknown.
    private static func workflowName(_ rawName: String, arguments: String?) -> String? {
        if rawName == ArchitectHandoffTool.toolName { return nil }
        guard rawName == RunWorkflowTool.toolName else {
            return humanize(String(rawName.dropFirst(WorkflowTool.namePrefix.count)))
        }
        guard let data = arguments?.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let key = (json["workflow"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !key.isEmpty
        else { return nil }
        if let id = UUID(uuidString: key) { return WorkflowCallNames.name(for: id) }
        return key
    }

    /// Action-aware label for `osaurus_inspect` (status / list / describe).
    private static func inspectLabel(running: Bool, arguments: String?) -> String {
        switch actionArgument(from: arguments) {
        case "status":
            return running ? L("Checking Osaurus status") : L("Checked Osaurus status")
        case "list":
            return running ? L("Listing Osaurus items") : L("Listed Osaurus items")
        case "describe":
            return running ? L("Inspecting an Osaurus item") : L("Inspected an Osaurus item")
        default:
            return running ? L("Inspecting Osaurus") : L("Inspected Osaurus")
        }
    }

    private static func actionArgument(from arguments: String?) -> String? {
        guard let arguments,
            let data = arguments.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let action = json["action"] as? String
        else { return nil }
        return action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func searchLabel(_ rawName: String, running: Bool, arguments: String?) -> String {
        let onWeb = rawName == "web_search" || rawName == "search_and_extract"
        guard let query = searchQuery(from: arguments) else {
            // No query parsed yet (e.g. arguments still streaming) — fall back
            // to a clean verb-only form rather than a dangling "Searched for".
            if running { return onWeb ? L("Searching the web") : L("Searching") }
            return onWeb ? L("Searched the web") : L("Searched")
        }
        let verb: String
        if running {
            verb = onWeb ? L("Searching the web for") : L("Searching")
        } else {
            verb = onWeb ? L("Searched the web for") : L("Searched for")
        }
        return "\(verb) “\(query)”"
    }

    /// Extract a non-empty, length-capped `query` string from a tool call's raw
    /// JSON arguments for use in the title. Returns nil when absent/blank.
    private static func searchQuery(from arguments: String?) -> String? {
        guard let arguments,
            let data = arguments.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let raw = json["query"] as? String
        else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let maxLen = 64
        return trimmed.count > maxLen ? String(trimmed.prefix(maxLen - 1)) + "…" : trimmed
    }

    /// Generic fallback: underscores/dashes → spaces, sentence-cased.
    /// `weather_lookup` → "Weather lookup". Keeps arbitrary plugin/MCP names
    /// readable without a curated entry.
    private static func humanize(_ raw: String) -> String {
        let spaced =
            raw
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespaces)
        guard let first = spaced.first else { return raw }
        let sentenceCased = first.uppercased() + spaced.dropFirst()
        // Acronyms must not read as lowercase words ("Detect pii"). Whole-word
        // replacement so e.g. a hypothetical "piix" stays untouched.
        var result = sentenceCased
        for (word, acronym) in [("pii", "PII"), ("Pii", "PII"), ("url", "URL"), ("Url", "URL")] {
            result = result.replacingOccurrences(
                of: "\\b\(word)\\b", with: acronym, options: .regularExpression)
        }
        return result
    }

    /// Curated labels for built-in tools. Agent-loop tools (`todo`, `complete`,
    /// `clarify`) are listed for completeness even though they render as
    /// first-class UI rather than chips.
    private static let curated: [String: ToolLabel] = [
        // The Architect, in the words of the person it is making a workflow for.
        "workflow_draft": ToolLabel(L("Shaping your workflow"), L("Shaped your workflow")),
        "workflow_test": ToolLabel(L("Trying it out"), L("Tried it out")),
        "workflow_propose_save": ToolLabel(L("Getting it ready to add"), L("Ready to add")),
        "workflow_runs": ToolLabel(L("Looking at how it ran"), L("Looked at how it ran")),
        "workflow_discover": ToolLabel(L("Looking for what it can use"), L("Looked for what it can use")),

        // Database
        "db_schema": ToolLabel(L("Reading the database schema"), L("Read the database schema")),
        "db_create_table": ToolLabel(L("Creating a database table"), L("Created a database table")),
        "db_alter_table": ToolLabel(L("Updating a table’s structure"), L("Updated a table’s structure")),
        "db_insert": ToolLabel(L("Inserting into the database"), L("Inserted into the database")),
        "db_upsert": ToolLabel(L("Saving to the database"), L("Saved to the database")),
        "db_import": ToolLabel(L("Importing data into the database"), L("Imported data into the database")),
        "db_export": ToolLabel(L("Exporting data from the database"), L("Exported data from the database")),
        "db_update": ToolLabel(L("Updating the database"), L("Updated the database")),
        "db_delete": ToolLabel(L("Deleting from the database"), L("Deleted from the database")),
        "db_query": ToolLabel(L("Querying the database"), L("Queried the database")),
        "db_execute": ToolLabel(L("Running a database command"), L("Ran a database command")),
        "db_migrate": ToolLabel(L("Migrating the database"), L("Migrated the database")),
        "db_restore": ToolLabel(L("Restoring the database"), L("Restored the database")),
        "db_define_view": ToolLabel(L("Defining a database view"), L("Defined a database view")),
        "db_drop_view": ToolLabel(L("Removing a database view"), L("Removed a database view")),
        "db_list_views": ToolLabel(L("Listing database views"), L("Listed database views")),
        "db_run_view": ToolLabel(L("Running a database view"), L("Ran a database view")),

        // Sandbox — "in sandbox" suffix makes the execution context explicit.
        "sandbox_init_pending": ToolLabel(L("Preparing sandbox"), L("Prepared sandbox")),
        "sandbox_exec": ToolLabel(L("Running a command in sandbox"), L("Ran a command in sandbox")),
        "sandbox_read_file": ToolLabel(L("Reading a file in sandbox"), L("Read a file in sandbox")),
        "sandbox_write_file": ToolLabel(L("Writing a file in sandbox"), L("Wrote a file in sandbox")),
        "sandbox_edit_file": ToolLabel(L("Editing a file in sandbox"), L("Edited a file in sandbox")),
        "sandbox_search_files": ToolLabel(L("Searching files in sandbox"), L("Searched files in sandbox")),
        "sandbox_install": ToolLabel(
            L("Installing dependencies in sandbox"),
            L("Installed dependencies in sandbox")
        ),
        "sandbox_process": ToolLabel(L("Managing a process in sandbox"), L("Managed a process in sandbox")),
        "sandbox_plugin_register": ToolLabel(
            L("Registering a plugin in sandbox"),
            L("Registered a plugin in sandbox")
        ),
        "sandbox_secret_check": ToolLabel(L("Checking a secret in sandbox"), L("Checked a secret in sandbox")),
        "sandbox_secret_set": ToolLabel(L("Saving a secret in sandbox"), L("Saved a secret in sandbox")),

        // Folder / file
        "file_read": ToolLabel(L("Reading a file"), L("Read a file")),
        "file_write": ToolLabel(L("Writing a file"), L("Wrote a file")),
        "file_edit": ToolLabel(L("Editing a file"), L("Edited a file")),
        "file_search": ToolLabel(L("Searching files"), L("Searched files")),
        "file_tree": ToolLabel(L("Browsing files"), L("Browsed files")),
        "shell_run": ToolLabel(L("Running a command"), L("Ran a command")),
        "detect_pii": ToolLabel(
            L("Scanning for personal information"), L("Scanned for personal information")),
        "redact_file": ToolLabel(
            L("Redacting personal information"), L("Redacted personal information")),
        "git_status": ToolLabel(L("Checking git status"), L("Checked git status")),
        "git_diff": ToolLabel(L("Viewing changes"), L("Viewed changes")),
        "git_log": ToolLabel(L("Reading commit history"), L("Read commit history")),
        "git_commit": ToolLabel(L("Committing changes"), L("Committed changes")),

        // Osaurus self-management. `osaurus_config` / `osaurus_inspect` are
        // action-aware (see configLabel / inspectLabel); these cover the rest.
        "osaurus_help": ToolLabel(L("Reading the Osaurus guide"), L("Read the Osaurus guide")),

        // General built-ins
        "capabilities_discover": ToolLabel(L("Searching capabilities"), L("Searched capabilities")),
        "capabilities_load": ToolLabel(L("Loading capabilities"), L("Loaded capabilities")),
        "search_memory": ToolLabel(L("Searching memory"), L("Searched memory")),
        "remember": ToolLabel(L("Saving to memory"), L("Saved to memory")),
        "read_fold": ToolLabel(L("Rereading an earlier topic"), L("Reread an earlier topic")),
        "working_notes": ToolLabel(L("Using its notes"), L("Used its notes")),
        "render_chart": ToolLabel(L("Rendering a chart"), L("Rendered a chart")),
        "calculate": ToolLabel(L("Calculating"), L("Calculated")),
        // `image` is handled by `imageLabel` (mode-aware: generate vs edit).
        "share_artifact": ToolLabel(L("Sharing a file"), L("Shared a file")),
        "speak": ToolLabel(L("Speaking"), L("Spoke")),
        "notify": ToolLabel(L("Sending a notification"), L("Sent a notification")),
        "ask_owner": ToolLabel(L("Asking the owner"), L("Asked the owner")),
        "schedule_next_run": ToolLabel(L("Scheduling the next run"), L("Scheduled the next run")),
        "cancel_next_run": ToolLabel(L("Canceling the scheduled run"), L("Canceled the scheduled run")),

        // Agent-loop (rendered as first-class UI, listed for completeness)
        "todo": ToolLabel(L("Updating the task list"), L("Updated the task list")),
        "status": ToolLabel(L("Checking what's running"), L("Checked what's running")),
        "complete": ToolLabel(L("Finishing up"), L("Finished")),
        "clarify": ToolLabel(L("Asking a question"), L("Asked a question")),
        // Picker-backed folder attach: rendered as a normal chip so the
        // attached folder stays visible in scroll-back.
        "prompt_working_folder": ToolLabel(L("Asking for a folder"), L("Attached a folder")),
    ]
}
