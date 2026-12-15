//
//  FolderToolsResilienceTests.swift
//
//  Pin the resilience contract for the folder built-ins. Every tool
//  must return a structured `ToolEnvelope` failure (with `field` +
//  `expected`) for the common malformed shapes quantized models emit —
//  not a bare `FolderToolError.invalidArguments` prose message.
//
//  Cases covered (per tool, where applicable):
//    - missing required arg            → `invalid_args` with `field`
//    - required arg as wrong type      → `invalid_args` with `field`
//    - empty required string           → `invalid_args` with `field`
//    - empty optional string filler    → preflight drops the key
//    - extra unknown key               → `invalid_args` (preflight)
//    - JSON-encoded scalar / array     → coerced through preflight
//
//  Tools without required args (file_tree, git_status, git_diff) skip
//  the missing/empty/wrong-type rows.
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct FolderToolsResilienceTests {

    private func tmpRoot() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-folder-tools-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true
        )
        return dir
    }

    private func failureField(_ result: String) -> String? {
        EnvelopeAssertions.failureField(result)
    }

    private func failureKind(_ result: String) -> String? {
        EnvelopeAssertions.failureKind(result)
    }

    // MARK: - file_read

    @Test func fileRead_missingPath() async throws {
        let tool = FileReadTool(rootPath: tmpRoot())
        let result = try await tool.execute(argumentsJSON: "{}")
        #expect(ToolEnvelope.isError(result))
        #expect(failureKind(result) == "invalid_args")
        #expect(failureField(result) == "path")
    }

    @Test func fileRead_pathWrongType() async throws {
        let tool = FileReadTool(rootPath: tmpRoot())
        let result = try await tool.execute(argumentsJSON: #"{"path": 42}"#)
        #expect(ToolEnvelope.isError(result))
        #expect(failureField(result) == "path")
    }

    @Test func fileRead_emptyPath() async throws {
        let tool = FileReadTool(rootPath: tmpRoot())
        // `requireString` rejects empty without `allowEmpty: true`, so this
        // surfaces as a pointed `must not be empty` envelope rather than
        // continuing with `path: ""`.
        let result = try await tool.execute(argumentsJSON: #"{"path": ""}"#)
        #expect(ToolEnvelope.isError(result))
        #expect(failureField(result) == "path")
    }

    /// RTF is authored UTF-8 source in a workspace. Attachment ingestion may
    /// render it, but file_read must preserve the control words needed for
    /// exact verification and file_edit.
    @Test @MainActor func fileRead_rtfPreservesRawSource() async throws {
        let root = tmpRoot()
        let body = "Hello rich world — extracted via DocumentParser."
        let attributed = NSAttributedString(string: body)
        guard
            let rtfData = attributed.rtf(
                from: NSRange(location: 0, length: attributed.length)
            )
        else {
            Issue.record("Could not synthesise RTF fixture via NSAttributedString")
            return
        }
        let path = root.appendingPathComponent("note.rtf")
        try rtfData.write(to: path)

        let tool = FileReadTool(rootPath: root)
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "note.rtf"}"#
        )
        #expect(ToolEnvelope.isSuccess(result))
        let text = EnvelopeAssertions.successText(result) ?? ""
        #expect(text.contains(#"{\rtf"#))
        #expect(text.contains("Hello rich world"))
        #expect(text.contains(#"\f0"#))
    }

    /// Pins the binary-sniff branch: a non-rich file whose first 4KB
    /// contains a NUL byte must surface as
    /// `kind: execution_error, retryable: false` so the agent loop
    /// pivots instead of retrying. Previously the raw NSCocoa text
    /// flowed through `retryable: true`.
    ///
    /// `FileReadTool` throws `FolderToolError.binaryContent` (matching
    /// the `fileNotFound` convention); `ToolRegistry` wraps that into
    /// the canonical envelope via `ToolEnvelope.fromError`. We mirror
    /// the registry's wrap-on-catch here so the assertion runs against
    /// the exact bytes the model would see.
    @Test func fileRead_binaryReturnsNonRetryable() async throws {
        let root = tmpRoot()
        var bytes = Data(count: 4096)
        bytes[7] = 0xFF
        bytes[13] = 0x00  // NUL byte well inside the sniff window
        bytes[19] = 0xAB
        let path = root.appendingPathComponent("blob.bin")
        try bytes.write(to: path)

        let tool = FileReadTool(rootPath: root)
        let envelope: String
        do {
            envelope = try await tool.execute(
                argumentsJSON: #"{"path": "blob.bin"}"#
            )
        } catch {
            envelope = ToolEnvelope.fromError(error, tool: tool.name)
        }
        #expect(ToolEnvelope.isError(envelope))
        #expect(failureKind(envelope) == "execution_error")
        #expect(EnvelopeAssertions.failureRetryable(envelope) == false)
        let message = EnvelopeAssertions.failureMessage(envelope) ?? ""
        #expect(
            message.contains("binary"),
            "binary envelope missing the explanatory hint: \(message)"
        )
    }

    /// A read-only folder (Keeper on Downloads) has no `shell_run`, so a
    /// binary or image read must not point at it.
    @Test func binaryEnvelope_namesShellRunOnlyWhenTheTurnHasIt() {
        let image = FolderToolError.binaryContent(path: "photo.png", ext: "png", detail: .image)
        let pdf = FolderToolError.binaryContent(path: "scan.pdf", ext: "pdf", detail: .imageOnlyPdf)
        let blob = FolderToolError.binaryContent(path: "blob.bin", ext: "bin", detail: .nulByte)

        let readOnly = ToolExecutionScope(exposed: [])
        readOnly.activate(["file_read", "file_search"])
        ChatExecutionContext.$toolExecutionScope.withValue(readOnly) {
            for error in [image, pdf, blob] {
                let message = EnvelopeAssertions.failureMessage(ToolEnvelope.fromError(error, tool: "file_read")) ?? ""
                #expect(!message.contains("shell_run"), "\(message)")
            }
        }

        let withShell = ToolExecutionScope(exposed: [])
        withShell.activate(["file_read", "shell_run"])
        ChatExecutionContext.$toolExecutionScope.withValue(withShell) {
            let message = EnvelopeAssertions.failureMessage(ToolEnvelope.fromError(blob, tool: "file_read")) ?? ""
            #expect(message.contains("shell_run"), "\(message)")
        }
    }

    /// Regression for the old `(empty file)` lie at the bottom of
    /// `FileReadTool.execute`. A single oversized line now returns the
    /// leading slice inside the success envelope plus a truncation note,
    /// instead of pretending the file had no content.
    @Test func fileRead_oversizedFirstLineWrappedInEnvelope() async throws {
        let root = tmpRoot()
        let path = root.appendingPathComponent("wide.txt")
        // Above `ToolOutputCaps.fileReadMax`: files under the adaptive
        // ceiling now serve whole, so the partial-line contract this test
        // pins only engages past it.
        let oversized = String(repeating: "a", count: ToolOutputCaps.fileReadMax + 10_000)
        try oversized.write(to: path, atomically: true, encoding: .utf8)

        let tool = FileReadTool(rootPath: root)
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "wide.txt"}"#
        )
        #expect(ToolEnvelope.isSuccess(result))
        let payload = try #require(EnvelopeAssertions.successPayload(result))
        let text = EnvelopeAssertions.successText(result) ?? ""
        #expect(text.hasPrefix("     1|"), "got: \(text.prefix(40))")
        #expect(text.contains("(empty file)") == false)
        // The char cap cut line 1 mid-way: it is reported as PARTIAL, not
        // counted as an included line (honest partial-line accounting).
        #expect(text.contains("line 1 is only PARTIALLY shown"))
        #expect(payload["partial_line"] as? Int == 1)
        #expect(payload["truncated"] as? Bool == true)
        #expect(payload["raw_bytes_truncated"] as? Bool == false)
        // No continuation offer: re-reading from the same start line cannot
        // advance past a single line longer than the cap — advertising one
        // would send the model into a same-args loop.
        #expect(payload["next_start_line"] == nil)
        #expect(payload["next_end_line"] == nil)
    }

    /// Issue #2098 evolution: a ~14KB, 499-line source file used to be cut
    /// by the 15K render cap (gutters pushed the render past it), forcing a
    /// truthful-truncation + continuation contract. Under the adaptive cap
    /// (`ToolOutputCaps.fileReadMax`) a file this size now serves WHOLE in
    /// one call — the stronger guarantee that supersedes the original
    /// regression. Continuation semantics for genuinely oversized files are
    /// pinned in `FileReadAdaptiveCapTests`.
    @Test func fileRead_renderedCapTruncationCarriesExactContinuation() async throws {
        let root = tmpRoot()
        // 498 content lines with unicode (the reporter's file had unicode
        // characters) + a final sentinel line. ~28 chars/line ≈ 14K chars,
        // rendered at +8 chars/line of gutter ≈ 18K > the 15K cap.
        var lines = (1 ... 498).map { String(format: "línea %03d — carga de la tira", $0) }
        lines.append("FINAL_SENTINEL_LINE_499 ✓")
        let content = lines.joined(separator: "\n")
        let path = root.appendingPathComponent("BeatStrip.ino")
        try content.write(to: path, atomically: true, encoding: .utf8)

        let tool = FileReadTool(rootPath: root)
        let first = try await tool.execute(argumentsJSON: #"{"path": "BeatStrip.ino"}"#)
        #expect(ToolEnvelope.isSuccess(first))
        let payload = try #require(EnvelopeAssertions.successPayload(first))

        // The whole file was loaded AND fully rendered: no truncation, no
        // continuation, and the model sees the last line in the first call.
        #expect(payload["raw_bytes_truncated"] as? Bool == false)
        #expect(payload["total_lines"] as? Int == 499)
        #expect(payload["total_lines_exact"] as? Bool == true)
        #expect(payload["truncated"] as? Bool == false)
        #expect(payload["end_line"] as? Int == 499)
        #expect(payload["next_start_line"] == nil)
        #expect(payload["next_end_line"] == nil)
        let text = try #require(payload["text"] as? String)
        #expect(text.contains("FINAL_SENTINEL_LINE_499"))
    }

    /// Raw text / CSV reads are part of the prompt-building hot path. A
    /// huge file should be capped before full-file loading, with explicit
    /// envelope metadata so the model understands it only saw a prefix.
    @Test func fileRead_largeRawFileCapsBytesBeforeDecode() async throws {
        let root = tmpRoot()
        let path = root.appendingPathComponent("huge.csv")
        let size = 6 * 1024 * 1024
        try Data(repeating: 0x61, count: size).write(to: path)

        let tool = FileReadTool(rootPath: root)
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "huge.csv"}"#
        )

        #expect(ToolEnvelope.isSuccess(result))
        let payload = try #require(EnvelopeAssertions.successPayload(result))
        let text = try #require(payload["text"] as? String)
        let bytesRead = try #require(payload["bytes_read"] as? Int)
        let byteLimit = try #require(payload["byte_limit"] as? Int)
        let fileSize = try #require(payload["file_size"] as? Int)

        #expect(byteLimit == 5 * 1024 * 1024)
        #expect(bytesRead <= byteLimit)
        #expect(fileSize == size)
        #expect(payload["raw_bytes_truncated"] as? Bool == true)
        #expect(payload["total_lines_exact"] as? Bool == false)
        #expect(payload["truncated"] as? Bool == true)
        #expect(text.contains("raw read capped at 5 MiB"))
        // A byte-capped read must NOT advertise a line continuation: line
        // numbers cannot reach bytes that were never loaded.
        #expect(payload["next_start_line"] == nil)
        #expect(payload["next_end_line"] == nil)
    }

    /// The success payload carries a single line-numbered `text` field — no
    /// duplicate raw `content`. Sending both doubled the retained token cost
    /// of every read under `store:false`; the model reads ranges from `text`.
    @Test func fileRead_successPayloadIsSingleLineNumberedField() async throws {
        let root = tmpRoot()
        let path = root.appendingPathComponent("script.py")
        try "#!/usr/bin/env python3\nprint('ok')\n".write(
            to: path,
            atomically: true,
            encoding: .utf8
        )

        let tool = FileReadTool(rootPath: root)
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "script.py", "start_line": 1, "end_line": 1}"#
        )

        #expect(ToolEnvelope.isSuccess(result))
        #expect(result.contains(#"\/"#) == false)
        let payload = try #require(EnvelopeAssertions.successPayload(result))
        #expect(payload["path"] as? String == "script.py")
        // The duplicate raw-content field is gone.
        #expect(payload["content"] == nil)
        #expect(payload["start_line"] as? Int == 1)
        #expect(payload["end_line"] as? Int == 1)
        #expect(payload["total_lines"] as? Int == 2)
        #expect(payload["total_lines_exact"] as? Bool == true)
        #expect(payload["truncated"] as? Bool == false)
        #expect(payload["raw_bytes_truncated"] as? Bool == false)
        let text = try #require(payload["text"] as? String)
        #expect(text.contains("1|#!/usr/bin/env python3"))
        #expect(text.contains(#"\/"#) == false)
    }

    // MARK: - file_write

    @Test func fileWrite_missingContent() async throws {
        let tool = FileWriteTool(rootPath: tmpRoot())
        let result = try await tool.execute(argumentsJSON: #"{"path": "x.txt"}"#)
        #expect(ToolEnvelope.isError(result))
        #expect(failureField(result) == "content")
    }

    @Test func fileWrite_emptyContentIsAllowed() async throws {
        // Truncate-to-zero is a legitimate use of file_write; the tool
        // explicitly opts in via `allowEmpty: true`.
        let root = tmpRoot()
        let tool = FileWriteTool(rootPath: root)
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "empty.txt", "content": ""}"#
        )
        #expect(ToolEnvelope.isSuccess(result))
        let path = root.appendingPathComponent("empty.txt").path
        #expect(FileManager.default.fileExists(atPath: path))
    }

    /// `content` is optional in the schema, so the empty-optional drop in
    /// preflight used to remove `""` and the tool answered "Provide `content`
    /// (use `""` for an empty file)" to a call that did exactly that.
    @Test func fileWrite_emptyContentSurvivesPreflight() async throws {
        let root = tmpRoot()
        let tool = FileWriteTool(rootPath: root)
        let outcome = ToolRegistry.preflight(
            argumentsJSON: #"{"path": "ready.flag", "content": ""}"#,
            schema: tool.parameters,
            toolName: tool.name,
            preservingEmpty: tool.preservedEmptyStringArguments
        )
        guard case .ready(let argumentsJSON) = outcome else {
            Issue.record("preflight rejected an explicit empty content")
            return
        }
        let result = try await tool.execute(argumentsJSON: argumentsJSON)
        #expect(ToolEnvelope.isSuccess(result), "\(result)")
        let path = root.appendingPathComponent("ready.flag").path
        #expect((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) == 0)
    }

    @Test func fileWrite_rejectsLegacyWorkbookFormatsWithoutTouchingExistingFile() async throws {
        // `.xlsx` is generated natively (see FileWriteDocumentFormatsTests);
        // legacy binary spreadsheet formats have no writer and must refuse
        // without clobbering the existing bytes.
        let root = tmpRoot()
        let existing = root.appendingPathComponent("report.xls")
        let original = Data([0xD0, 0xCF, 0x11, 0xE0, 0x00])
        try original.write(to: existing)

        let tool = FileWriteTool(rootPath: root)
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "report.xls", "content": "not a workbook"}"#
        )

        #expect(ToolEnvelope.isError(result))
        #expect(failureKind(result) == "rejected")
        #expect(failureField(result) == "path")
        #expect(result.contains("spreadsheet format"))
        #expect(result.contains(".xlsx"))
        let after = try Data(contentsOf: existing)
        #expect(after == original)
    }

    @Test func fileWrite_allowsCSVTextOutput() async throws {
        let root = tmpRoot()
        let tool = FileWriteTool(rootPath: root)

        let result = try await tool.execute(
            argumentsJSON: #"{"path": "report.csv", "content": "month,total\nJan,1200\n"}"#
        )

        #expect(ToolEnvelope.isSuccess(result))
        let written = try String(
            contentsOf: root.appendingPathComponent("report.csv"),
            encoding: .utf8
        )
        #expect(written == "month,total\nJan,1200\n")
    }

    @Test func fileWrite_rejectsBinaryDocumentPackagesWithoutTouchingExistingFile() async throws {
        // `.docx`, `.pdf`, and `.pptx` are generated natively; everything below
        // has no writer and must refuse without clobbering the existing bytes.
        let root = tmpRoot()
        let cases: [(name: String, bytes: [UInt8])] = [
            ("legacy.doc", [0xD0, 0xCF, 0x11, 0xE0]),
            ("bundle.rtfd", [0x50, 0x4B, 0x03, 0x04]),
            ("deck.key", [0x50, 0x4B, 0x03, 0x04]),
            ("document.pages", [0x50, 0x4B, 0x03, 0x04]),
            ("document.odt", [0x50, 0x4B, 0x03, 0x04]),
        ]

        let tool = FileWriteTool(rootPath: root)
        for item in cases {
            let target = root.appendingPathComponent(item.name)
            let original = Data(item.bytes)
            try original.write(to: target)

            let result = try await tool.execute(
                argumentsJSON: #"{"path": "\#(item.name)", "content": "fake structured output"}"#
            )

            #expect(ToolEnvelope.isError(result))
            #expect(failureKind(result) == "rejected")
            #expect(failureField(result) == "path")
            let after = try Data(contentsOf: target)
            #expect(after == original)
        }
    }

    @Test func fileWrite_dryRunPreviewsDiffWithoutWritingOrLogging() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let root = tmpRoot()
        let path = root.appendingPathComponent("note.txt")
        try "alpha\nbeta\n".write(to: path, atomically: true, encoding: .utf8)
        let sessionId = "resilience-\(UUID().uuidString)"

        let result = try await env.run(
            FileWriteTool(rootPath: root),
            #"{"path": "note.txt", "content": "alpha\ngamma\n", "dry_run": true}"#,
            sessionId: sessionId, folder: root)

        #expect(ToolEnvelope.isSuccess(result))
        let payload = try #require(EnvelopeAssertions.successPayload(result))
        #expect(payload["kind"] as? String == "workspace_write_preview")
        #expect(payload["dry_run"] as? Bool == true)
        #expect(payload["applied"] as? Bool == false)
        let diff = try #require(payload["diff"] as? String)
        #expect(diff.contains("-beta"))
        #expect(diff.contains("+gamma"))

        let after = try String(contentsOf: path, encoding: .utf8)
        #expect(after == "alpha\nbeta\n")
        #expect(await env.journal.changeSets(for: sessionId).isEmpty)
    }

    @Test func fileWrite_applyLogsInspectableOperationHistory() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let root = tmpRoot()
        let sessionId = "resilience-\(UUID().uuidString)"

        let writeResult = try await env.run(
            FileWriteTool(rootPath: root),
            "{\"path\": \"nested/report.md\", \"content\": \"# Report\\n\"}",
            sessionId: sessionId, folder: root)
        #expect(ToolEnvelope.isSuccess(writeResult))
        let writePayload = try #require(EnvelopeAssertions.successPayload(writeResult))
        #expect(writePayload["kind"] as? String == "workspace_write_result")
        let opId = try #require(writePayload["operation_id"] as? String)
        let reference = try #require(writePayload["file_reference"] as? [String: Any])
        #expect(reference["kind"] as? String == "workspace_file")
        #expect(reference["path"] as? String == "nested/report.md")
        #expect(reference["exportable"] as? Bool == false)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("nested/report.md").path))

        let history = FileOperationHistoryTool(rootPath: root, journal: env.journal)
        let historyResult = try await env.call(history, #"{"limit": 5}"#, sessionId: sessionId)
        #expect(ToolEnvelope.isSuccess(historyResult))
        let historyPayload = try #require(EnvelopeAssertions.successPayload(historyResult))
        #expect(historyPayload["kind"] as? String == "file_operation_history")
        let entries = try #require(historyPayload["entries"] as? [[String: Any]])
        #expect(entries.count == 1)
        #expect(entries.first?["id"] as? String == opId)
        #expect(entries.first?["can_undo"] as? Bool == true)
        let files = try #require(entries.first?["files"] as? [[String: Any]])
        // The new parent directory is recorded too, so undo removes it.
        let created = files.filter { $0["change"] as? String == "created" }.compactMap { $0["path"] as? String }
        #expect(Set(created) == ["nested", "nested/report.md"])
    }

    @Test func fileWrite_appendBuildsLargeFilesAcrossBoundedCalls() async throws {
        let root = tmpRoot()
        let path = root.appendingPathComponent("index.html")
        let tool = FileWriteTool(rootPath: root)

        let first = try await tool.execute(
            argumentsJSON: #"{"path":"index.html","content":"<html>\n"}"#
        )
        let second = try await tool.execute(
            argumentsJSON:
                #"{"path":"index.html","content":"<body>done</body>\n</html>","mode":"append"}"#
        )

        #expect(ToolEnvelope.isSuccess(first))
        #expect(ToolEnvelope.isSuccess(second))
        let payload = try #require(EnvelopeAssertions.successPayload(second))
        #expect(payload["mode"] as? String == "append")
        #expect(
            try String(contentsOf: path, encoding: .utf8)
                == "<html>\n<body>done</body>\n</html>"
        )
    }

    @Test func fileWrite_runnableArtifactReportsVerificationAndDiffScope() async throws {
        let root = tmpRoot()
        let content = (1 ... 100)
            .map { "<div data-row=\"\($0)\"></div>" }
            .joined(separator: "\n")
        let arguments = try JSONSerialization.data(withJSONObject: [
            "path": "index.html",
            "content": content,
        ])

        let result = try await FileWriteTool(rootPath: root).execute(
            argumentsJSON: String(decoding: arguments, as: UTF8.self)
        )

        let payload = try #require(EnvelopeAssertions.successPayload(result))
        #expect(payload["content_write_complete"] as? Bool == true)
        #expect(payload["content_sha256"] as? String == WorkspaceWriteSafety.contentSHA256(content))
        #expect(payload["before_content_sha256"] == nil)
        #expect(payload["diff_truncated"] as? Bool == true)
        #expect(
            (payload["diff_truncation_note"] as? String)?
                .contains("full content was applied") == true
        )
        let verification = try #require(payload["verification"] as? [String: Any])
        #expect(verification["status"] as? String == "not_run")
        #expect((verification["next_action"] as? String)?.contains("before claiming") == true)
    }

    @Test func fileWrite_rejectsExistingNonUTF8TextTarget() async throws {
        let root = tmpRoot()
        let path = root.appendingPathComponent("blob.txt")
        let original = Data([0xFF, 0x00, 0xAB])
        try original.write(to: path)

        let tool = FileWriteTool(rootPath: root)
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "blob.txt", "content": "replacement"}"#
        )

        #expect(ToolEnvelope.isError(result))
        #expect(failureKind(result) == "rejected")
        #expect(failureField(result) == "path")
        let after = try Data(contentsOf: path)
        #expect(after == original)
    }

    @Test @MainActor func fileWrite_unknownKeyIsRejected() {
        // `additionalProperties: false` kicks in during preflight
        // validation; the model gets a structured envelope pointing at
        // the offending key without ever touching the filesystem.
        let tool = FileWriteTool(rootPath: tmpRoot())
        let outcome = ToolRegistry.shared.preflightForTest(
            argumentsJSON: #"{"path": "x.txt", "content": "hi", "extra": "nope"}"#,
            schema: tool.parameters,
            toolName: tool.name
        )
        switch outcome {
        case .rejected(let envelope):
            #expect(failureKind(envelope) == "invalid_args")
            #expect(failureField(envelope) == "extra")
        case .ready(let argsJSON):
            Issue.record("preflight should have rejected the extra key, got: \(argsJSON)")
        }
    }

    /// A schema rejection is a pure function of the arguments: the identical
    /// call fails identically, so the envelope must say `retryable: false`
    /// (a model that trusted `retryable: true` re-sent one rejected
    /// `file_write` for an hour and a half).
    @Test @MainActor func fileWrite_schemaRejectionIsNotRetryableAsIssued() throws {
        let tool = FileWriteTool(rootPath: tmpRoot())
        let outcome = ToolRegistry.shared.preflightForTest(
            argumentsJSON: #"{"path": "x.txt", "content": "hi", "extra": "nope"}"#,
            schema: tool.parameters,
            toolName: tool.name
        )
        guard case .rejected(let envelope) = outcome else {
            Issue.record("preflight should have rejected the extra key")
            return
        }
        let data = try #require(envelope.data(using: .utf8))
        let dict = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(dict["kind"] as? String == "invalid_args")
        #expect(dict["retryable"] as? Bool == false)
    }

    /// `content` has no maximum length — neither in the schema the model
    /// sees nor in the description. The 30,000-character cap that used to
    /// live here made every generated document above 30K impossible
    /// (documents are rendered whole, so they cannot be appended).
    @Test @MainActor func fileWrite_contentHasNoLengthCap() async throws {
        let root = tmpRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = FileWriteTool(rootPath: root)
        guard case .some(.object(let schema)) = tool.parameters,
            case .some(.object(let properties)) = schema["properties"],
            case .some(.object(let content)) = properties["content"]
        else {
            Issue.record("file_write should expose an object content schema")
            return
        }
        #expect(content["maxLength"] == nil)
        guard case .some(.string(let description)) = content["description"] else {
            Issue.record("file_write content description should be a string")
            return
        }
        #expect(!description.lowercased().contains("maximum"))
        #expect(!description.contains("at most"))
        #expect(!tool.description.lowercased().contains("maximum"))
        #expect(description.contains(".xlsx"))
        #expect(description.contains(".docx"))
        #expect(description.contains(".pdf"))
        #expect(properties["source_path"] != nil)

        // The exact size the user report failed on ("got 34172").
        let large = String(repeating: "x", count: 34_172)
        let data = try JSONSerialization.data(withJSONObject: [
            "path": "large.txt",
            "content": large,
        ])
        let argumentsJSON = String(decoding: data, as: UTF8.self)
        guard case .ready = ToolRegistry.shared.preflightForTest(
            argumentsJSON: argumentsJSON,
            schema: tool.parameters,
            toolName: tool.name
        ) else {
            Issue.record("preflight must not reject a 34,172-character write")
            return
        }
        let result = try await tool.execute(argumentsJSON: argumentsJSON)
        #expect(ToolEnvelope.isSuccess(result), "34,172-character write failed: \(result)")
        let written = try String(contentsOf: root.appendingPathComponent("large.txt"), encoding: .utf8)
        #expect(written.count == 34_172)
    }

    /// Text-file semantics are unchanged by the cap removal: overwrite
    /// replaces, append extends, and overwrite after append replaces again.
    @Test @MainActor func fileWrite_textAppendAndOverwriteSemanticsUnchanged() async throws {
        let root = tmpRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = FileWriteTool(rootPath: root)
        let url = root.appendingPathComponent("notes.md")

        let first = try await tool.execute(argumentsJSON: ##"{"path": "notes.md", "content": "# One\n"}"##)
        #expect(ToolEnvelope.isSuccess(first), "\(first)")
        #expect((try String(contentsOf: url, encoding: .utf8)) == "# One\n")

        let appended = try await tool.execute(
            argumentsJSON: ##"{"path": "notes.md", "content": "# Two\n", "mode": "append"}"##
        )
        #expect(ToolEnvelope.isSuccess(appended), "\(appended)")
        #expect((try String(contentsOf: url, encoding: .utf8)) == "# One\n# Two\n")

        let overwritten = try await tool.execute(
            argumentsJSON: ##"{"path": "notes.md", "content": "# Three\n", "mode": "overwrite"}"##
        )
        #expect(ToolEnvelope.isSuccess(overwritten), "\(overwritten)")
        #expect((try String(contentsOf: url, encoding: .utf8)) == "# Three\n")
    }

    /// Neither `content` nor `source_path` is nothing to write; both at once
    /// is ambiguous. Each is a structured, non-retryable argument error.
    @Test @MainActor func fileWrite_contentOrSourcePathIsRequired() async throws {
        let root = tmpRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = FileWriteTool(rootPath: root)

        let neither = try await tool.execute(argumentsJSON: #"{"path": "a.txt"}"#)
        #expect(failureKind(neither) == "invalid_args")
        #expect(failureField(neither) == "content")

        try "x".write(to: root.appendingPathComponent("src.md"), atomically: true, encoding: .utf8)
        let both = try await tool.execute(
            argumentsJSON: #"{"path": "a.txt", "content": "y", "source_path": "src.md"}"#
        )
        #expect(failureKind(both) == "invalid_args")
        #expect(failureField(both) == "source_path")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path))

        let missing = try await tool.execute(
            argumentsJSON: #"{"path": "a.txt", "source_path": "nope.md"}"#
        )
        #expect(failureKind(missing) == "not_found")
        #expect(failureField(missing) == "source_path")
    }

    // MARK: - file_edit

    @Test func fileEdit_emptyOldStringIsRejected() async throws {
        let tool = FileEditTool(rootPath: tmpRoot())
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "f.txt", "old_string": "", "new_string": "x"}"#
        )
        #expect(ToolEnvelope.isError(result))
        #expect(failureField(result) == "old_string")
    }

    @Test func fileEdit_emptyNewStringIsAllowed() async throws {
        // Empty new_string deletes the matched text; the tool opts into
        // it via `allowEmpty: true`. Validation should not block before
        // execution (the file-not-found path can fail later).
        let root = tmpRoot()
        let path = root.appendingPathComponent("f.txt")
        try "hello world".write(to: path, atomically: true, encoding: .utf8)
        let tool = FileEditTool(rootPath: root)
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "f.txt", "old_string": "world", "new_string": ""}"#
        )
        #expect(ToolEnvelope.isSuccess(result))
        let payload = try #require(EnvelopeAssertions.successPayload(result))
        let reference = try #require(payload["file_reference"] as? [String: Any])
        #expect(reference["path"] as? String == "f.txt")
        #expect(payload["risk_level"] as? String == "low")
        let envelope = try #require(
            JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        )
        let warnings = envelope["warnings"] as? [String] ?? []
        #expect(!warnings.contains { $0.contains("overwrite an existing file") })
        let after = try String(contentsOf: path, encoding: .utf8)
        #expect(after == "hello ")
    }

    @Test func fileEdit_dryRunPreviewsDiffWithoutMutatingOrLogging() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let root = tmpRoot()
        let path = root.appendingPathComponent("f.txt")
        try "hello world\n".write(to: path, atomically: true, encoding: .utf8)
        let sessionId = "resilience-\(UUID().uuidString)"

        let result = try await env.run(
            FileEditTool(rootPath: root),
            #"{"path": "f.txt", "old_string": "world", "new_string": "mars", "dry_run": true}"#,
            sessionId: sessionId, folder: root)

        #expect(ToolEnvelope.isSuccess(result))
        let payload = try #require(EnvelopeAssertions.successPayload(result))
        #expect(payload["kind"] as? String == "workspace_write_preview")
        #expect(payload["operation"] as? String == "file_edit")
        let diff = try #require(payload["diff"] as? String)
        #expect(diff.contains("-hello world"))
        #expect(diff.contains("+hello mars"))

        let after = try String(contentsOf: path, encoding: .utf8)
        #expect(after == "hello world\n")
        #expect(await env.journal.changeSets(for: sessionId).isEmpty)
    }

    @Test func fileEdit_duplicateMatchReturnsStructuredArgumentError() async throws {
        let root = tmpRoot()
        let path = root.appendingPathComponent("f.txt")
        try "same\nsame\n".write(to: path, atomically: true, encoding: .utf8)

        let tool = FileEditTool(rootPath: root)
        let result = try await tool.execute(
            argumentsJSON: #"{"path": "f.txt", "old_string": "same", "new_string": "other"}"#
        )

        #expect(ToolEnvelope.isError(result))
        #expect(failureKind(result) == "invalid_args")
        #expect(failureField(result) == "old_string")
        let after = try String(contentsOf: path, encoding: .utf8)
        #expect(after == "same\nsame\n")
    }

    @Test func fileOperationHistory_requiresSessionContext() async throws {
        let tool = FileOperationHistoryTool(rootPath: tmpRoot())
        let result = try await tool.execute(argumentsJSON: "{}")
        #expect(ToolEnvelope.isError(result))
        #expect(failureKind(result) == "unavailable")
    }

    // MARK: - file_edit argument hints

    /// Observed live (Ornith 1.5 9B): `slide`/`sheet` sent at the top level
    /// of `file_edit`. The call stays rejected, but the message now says
    /// where the key belongs and that a plain text swap needs no `slide`.
    @Test func fileEdit_topLevelDocumentKeyIsRejectedWithPlacementHint() async throws {
        let tool = FileEditTool(rootPath: tmpRoot())
        let outcome = await ToolRegistry.shared.preflightForTest(
            argumentsJSON: #"{"path":"deck.pptx","old_string":"Lisbon","new_string":"Lyon","slide":3}"#,
            schema: tool.parameters, toolName: tool.name, hint: tool.argumentHint)
        guard case .rejected(let envelope) = outcome else {
            Issue.record("expected a rejection, got \(outcome)")
            return
        }
        #expect(EnvelopeAssertions.failureField(envelope) == "slide")
        let message = EnvelopeAssertions.failureMessage(envelope) ?? ""
        #expect(message.contains("Unexpected property `slide`."), "\(message)")
        #expect(message.contains(". `slide` belongs inside an `operations` entry"), "\(message)")
        #expect(message.contains("\"op\": \"replace_text\""), "\(message)")
        #expect(message.contains("needs no `slide`"), "\(message)")

        // Keys without a hint keep the plain validator message.
        let plain = await ToolRegistry.shared.preflightForTest(
            argumentsJSON: #"{"path":"a.txt","old_string":"x","new_string":"y","bogus":1}"#,
            schema: tool.parameters, toolName: tool.name, hint: tool.argumentHint)
        guard case .rejected(let plainEnvelope) = plain else {
            Issue.record("expected a rejection, got \(plain)")
            return
        }
        #expect(!(EnvelopeAssertions.failureMessage(plainEnvelope) ?? "").contains("belongs inside"))
    }

    /// A stringified `edits` array (the model double-encoded the JSON) is
    /// unwrapped by coercion when it parses; a broken string is still
    /// rejected, and the message says a string arrived.
    @Test func fileEdit_stringifiedEditsArrayIsUnwrappedWhenValid() async throws {
        let tool = FileEditTool(rootPath: tmpRoot())
        let valid = await ToolRegistry.shared.preflightForTest(
            argumentsJSON: #"{"path":"a.md","edits":"[{\"old_string\":\"x\",\"new_string\":\"y\"}]"}"#,
            schema: tool.parameters, toolName: tool.name, hint: tool.argumentHint)
        guard case .ready(let args) = valid else {
            Issue.record("expected coercion to unwrap the stringified array, got \(valid)")
            return
        }
        #expect(args.contains(#""edits":[{"#), "\(args)")

        let broken = await ToolRegistry.shared.preflightForTest(
            argumentsJSON: #"{"path":"a.md","edits":"[{\"old_string\":\"x\",\"new_string\":\"y\"}"}"#,
            schema: tool.parameters, toolName: tool.name, hint: tool.argumentHint)
        guard case .rejected(let envelope) = broken else {
            Issue.record("expected a rejection, got \(broken)")
            return
        }
        #expect(EnvelopeAssertions.failureField(envelope) == "edits")
        #expect(EnvelopeAssertions.failureMessage(envelope)?.contains("not a string") == true)
    }

    // MARK: - file_undo

    /// Models routinely echo `path` alongside the `operation_id` they got
    /// from the write result (observed live: gemma-4-12B sent both, got the
    /// old blanket "Pass `operation_id` OR `path`, not both." rejection, and
    /// spiralled into a blind full-file rewrite). Agreeing arguments are
    /// redundant, not ambiguous — the undo must run.
    @Test func fileUndo_operationIdWithAgreeingPathUndoes() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let root = tmpRoot()
        let file = root.appendingPathComponent("CHANGELOG.md")
        try "original\n".write(to: file, atomically: true, encoding: .utf8)
        let sessionId = "resilience-\(UUID().uuidString)"

        let writeResult = try await env.run(
            FileWriteTool(rootPath: root), #"{"path": "CHANGELOG.md", "content": "clobbered\n"}"#,
            sessionId: sessionId, folder: root)
        let opId = try #require(
            EnvelopeAssertions.successPayload(writeResult)?["operation_id"] as? String
        )

        let undo = FileUndoTool(rootPath: root, journal: env.journal)
        let result = try await env.call(
            undo, #"{"operation_id": "\#(opId)", "path": "CHANGELOG.md"}"#, sessionId: sessionId)
        #expect(ToolEnvelope.isSuccess(result), "got: \(result)")
        let payload = try #require(EnvelopeAssertions.successPayload(result))
        #expect(payload["undone_count"] as? Int == 1)
        #expect(payload["undone_operation_id"] as? String == opId)
        #expect(payload["undone_tool"] as? String == "file_write")
        #expect((payload["undone"] as? [[String: Any]])?.first?["path"] as? String == "CHANGELOG.md")
        let after = try String(contentsOf: file, encoding: .utf8)
        #expect(after == "original\n")

        // A second undo of the same operation is refused, not re-applied.
        let again = try await env.call(undo, #"{"operation_id": "\#(opId)"}"#, sessionId: sessionId)
        #expect(ToolEnvelope.isError(again))
    }

    /// A genuine DISAGREEMENT (id belongs to one file, path names another)
    /// stays refused — but with a message that names the real file so the
    /// model can pick the right argument on the next call.
    @Test func fileUndo_operationIdWithConflictingPathIsRefusedWithDiagnosis() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let root = tmpRoot()
        try "keep\n".write(
            to: root.appendingPathComponent("a.txt"),
            atomically: true,
            encoding: .utf8
        )
        let sessionId = "resilience-\(UUID().uuidString)"

        let writeResult = try await env.run(
            FileWriteTool(rootPath: root), #"{"path": "a.txt", "content": "changed\n"}"#,
            sessionId: sessionId, folder: root)
        let opId = try #require(
            EnvelopeAssertions.successPayload(writeResult)?["operation_id"] as? String
        )

        let undo = FileUndoTool(rootPath: root, journal: env.journal)
        let result = try await env.call(
            undo, #"{"operation_id": "\#(opId)", "path": "other.txt"}"#, sessionId: sessionId)
        #expect(ToolEnvelope.isError(result))
        #expect(failureKind(result) == "invalid_args")
        let message = EnvelopeAssertions.failureMessage(result) ?? ""
        #expect(message.contains("a.txt"))
        #expect(message.contains("other.txt"))
        // The operation must NOT have been undone by the refused call.
        let after = try String(
            contentsOf: root.appendingPathComponent("a.txt"),
            encoding: .utf8
        )
        #expect(after == "changed\n")
    }

    /// Undo never overwrites a file the user edited after the agent's
    /// change: it reports the conflict and leaves the file alone.
    @Test func fileUndo_leavesFilesChangedSinceUntouched() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let root = tmpRoot()
        let file = root.appendingPathComponent("notes.txt")
        try "v1\n".write(to: file, atomically: true, encoding: .utf8)
        let sessionId = "resilience-\(UUID().uuidString)"

        _ = try await env.run(
            FileWriteTool(rootPath: root), #"{"path": "notes.txt", "content": "v2\n"}"#,
            sessionId: sessionId, folder: root)
        try "user edit\n".write(to: file, atomically: true, encoding: .utf8)

        let undo = FileUndoTool(rootPath: root, journal: env.journal)
        let result = try await env.call(undo, "{}", sessionId: sessionId)
        #expect(ToolEnvelope.isError(result))
        #expect((EnvelopeAssertions.failureMessage(result) ?? "").contains("notes.txt"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "user edit\n")
    }

    // MARK: - file_tree

    /// A wide directory (many sibling files) must not dump the whole listing
    /// into the retained context: files past the per-directory cap collapse
    /// into a `... +N more files` summary so the payload stays lean.
    @Test func fileTree_collapsesWideDirectory() async throws {
        let root = tmpRoot()
        for i in 0 ..< 600 {
            let name = "file_with_a_reasonably_long_name_\(i).txt"
            FileManager.default.createFile(
                atPath: root.appendingPathComponent(name).path,
                contents: Data("x".utf8)
            )
        }
        let tool = FileTreeTool(rootPath: root)
        let result = try await tool.execute(argumentsJSON: "{}")
        let text = EnvelopeAssertions.successText(result) ?? result
        #expect(text.contains("more files"))
        // Collapsing keeps the payload tiny vs. the ~600-line raw listing.
        #expect(text.count < 4000)
        // Only the per-directory cap worth of files is listed individually.
        let listedFiles = text.components(separatedBy: "\n").filter {
            $0.contains("file_with_a_reasonably_long_name_")
        }
        #expect(listedFiles.count == 20)
    }

    // MARK: - file_search

    @Test func fileSearch_missingPattern() async throws {
        let tool = FileSearchTool(rootPath: tmpRoot())
        let result = try await tool.execute(argumentsJSON: "{}")
        #expect(ToolEnvelope.isError(result))
        #expect(failureField(result) == "pattern")
    }

    @Test func fileSearch_contentPathsStayRootRelativeUnderSymlinkedRoot() async throws {
        // The gemma-4-12B `search-then-multi-file-edit` failure: eval (and
        // chat) workspaces live under `FileManager.temporaryDirectory` =
        // `/var/folders/...`, a macOS firmlink onto `/private/var/...`. The
        // enumerator returns REAL (`/private/var`) urls, the old naive
        // `hasPrefix(rootPath.path)` missed, and every nested match was
        // flattened to its basename — `src/client.py` reported as
        // `client.py:1: ...`. The model then fed `client.py` into
        // `file_edit`/`file_read` and got "File not found" for a file the
        // search itself had just reported, looping until the iteration cap.
        let root = tmpRoot()  // under temporaryDirectory → firmlinked path
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "from api import fetchDataV1\n".write(
            to: src.appendingPathComponent("client.py"),
            atomically: true,
            encoding: .utf8
        )

        let tool = FileSearchTool(rootPath: root)

        // Content mode: matched lines must carry the root-relative path.
        let content = try await tool.execute(
            argumentsJSON: #"{"pattern": "fetchDataV1"}"#
        )
        #expect(content.contains("src/client.py:1:"))
        #expect(!content.contains("\"client.py:1:"))

        // Files mode: the structured `path` field must be root-relative too.
        let files = try await tool.execute(
            argumentsJSON: #"{"pattern": "client.py", "target": "files"}"#
        )
        #expect(files.contains(#""path":"src\/client.py""#) || files.contains(#""path":"src/client.py""#))
    }

    @Test func fileRead_directoryListingPathsStayRootRelativeUnderSymlinkedRoot() async throws {
        // Same firmlink flattening as the search case, via the directory
        // listing route (`file_read` on a directory): nested entry `path`s
        // must be copy-pasteable into the next tool call.
        let root = tmpRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "x = 1\n".write(
            to: src.appendingPathComponent("client.py"),
            atomically: true,
            encoding: .utf8
        )

        let tool = FileReadTool(rootPath: root)
        let listing = try await tool.execute(argumentsJSON: #"{"path": "."}"#)
        #expect(listing.contains(#""path":"src\/client.py""#) || listing.contains(#""path":"src/client.py""#))
    }

    @Test func fileRead_payloadCarriesLineFormatContract() async throws {
        // `duplicate-call-avoidance`: given `     1|41`, gemma-4-12B read
        // "1" as the first data value — the only gutter explanation lived
        // in the tool schema, far from the payload. Every file read result
        // must carry the one-line `line_format` self-description.
        let root = tmpRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try "41\n7\n".write(
            to: root.appendingPathComponent("numbers.txt"),
            atomically: true,
            encoding: .utf8
        )
        let tool = FileReadTool(rootPath: root)
        let result = try await tool.execute(argumentsJSON: #"{"path": "numbers.txt"}"#)
        #expect(result.contains("line_format"))
        #expect(result.contains("content starts after the first"))
    }

    // MARK: - shell_run

    @Test func shellRun_missingCommand() async throws {
        let tool = ShellRunTool(rootPath: tmpRoot())
        let result = try await tool.execute(argumentsJSON: "{}")
        #expect(ToolEnvelope.isError(result))
        #expect(failureField(result) == "command")
    }

    @Test @MainActor func shellRun_stringTimeoutPassesPreflight() {
        // The screenshot bug: `"timeout": "15"`. Preflight coercion must
        // accept the string-encoded integer and forward it as a native
        // value to the tool body; without this the validator would
        // surface a confusing `invalid_args` failure for what's a real
        // execution request.
        let tool = ShellRunTool(rootPath: tmpRoot())
        let outcome = ToolRegistry.shared.preflightForTest(
            argumentsJSON: #"{"command": "echo hi", "timeout": "15"}"#,
            schema: tool.parameters,
            toolName: tool.name
        )
        switch outcome {
        case .ready(let argsJSON):
            // Sanity: the rewrite turned the string into a native int.
            #expect(argsJSON.contains("\"timeout\":15"))
        case .rejected(let envelope):
            Issue.record("preflight rejected the call: \(envelope)")
        }
    }

    // MARK: - git_commit

    @Test func gitCommit_missingMessage() async throws {
        let tool = GitCommitTool(rootPath: tmpRoot())
        let result = try await tool.execute(argumentsJSON: "{}")
        #expect(ToolEnvelope.isError(result))
        #expect(failureField(result) == "message")
    }

    @Test @MainActor func gitCommit_filesAcceptsJSONEncodedArray() {
        // Local models occasionally emit `files: "[\"a.txt\", \"b.txt\"]"`.
        // Preflight coerces the stringified array to a native one before
        // dispatch; we assert the rewrite happened rather than executing
        // git against a non-repo tmp dir.
        let tool = GitCommitTool(rootPath: tmpRoot())
        let outcome = ToolRegistry.shared.preflightForTest(
            argumentsJSON: #"{"message": "x", "files": "[\"a.txt\"]"}"#,
            schema: tool.parameters,
            toolName: tool.name
        )
        switch outcome {
        case .ready(let argsJSON):
            #expect(argsJSON.contains("\"files\":[\"a.txt\"]"))
        case .rejected(let envelope):
            Issue.record("preflight rejected the call: \(envelope)")
        }
    }

    // MARK: - ShellRunOutputCollector (perf-shellrun-tasks)

    /// Pin Phase A's shellrun-tasks change: the collector is no longer
    /// an actor, so a chatty pipe doesn't spawn a `Task` per chunk.
    /// Concurrency stress here just confirms the lock-guarded class
    /// preserves chunk ordering and totals.
    @Test func shellRunCollector_handlesChunkFloodWithoutLoss() async {
        let collector = ShellRunOutputCollector()
        let chunkCount = 1_000

        // Fan out from many tasks to mimic readabilityHandler firing
        // off Foundation's IO queue. Lock contention is the path under
        // test — actor used to serialise via the cooperative executor;
        // the lock-guarded class must produce the same exact totals.
        await withTaskGroup(of: Void.self) { group in
            for i in 0 ..< chunkCount {
                let isStderr = i % 2 == 1
                let payload = Data("\(i)\n".utf8)
                group.addTask {
                    collector.append(payload, isStderr: isStderr)
                }
            }
        }

        let (stdout, stderr) = collector.snapshot()
        // Even halves go to stdout, odd halves to stderr → 500 chunks
        // each, regardless of arrival order.
        #expect(
            stdout.split(separator: "\n").count == chunkCount / 2,
            "stdout chunk count mismatch: \(stdout.split(separator: "\n").count)"
        )
        #expect(
            stderr.split(separator: "\n").count == chunkCount / 2,
            "stderr chunk count mismatch: \(stderr.split(separator: "\n").count)"
        )
    }

    @Test func shellRunCollector_lastActivityAdvancesOnAppend() async throws {
        let collector = ShellRunOutputCollector()
        let before = collector.lastActivity
        // Even a 1ms wait is enough for `Date()` to tick.
        try await Task.sleep(nanoseconds: 5_000_000)
        collector.append(Data("hello".utf8), isStderr: false)
        let after = collector.lastActivity
        #expect(after > before)
    }
}
