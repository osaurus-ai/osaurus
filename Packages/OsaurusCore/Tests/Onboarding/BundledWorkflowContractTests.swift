//
//  BundledWorkflowContractTests.swift
//  OsaurusCoreTests
//
//  The bundled default workflows and prepared asks against the real tools
//  they call: each passes the strict validator, every tool step sends only
//  arguments its tool declares, and each code step reads the result shape
//  its tool really returns. Eval fixtures alone let a step that read the
//  wrong field pass.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Bundled workflow contracts")
@MainActor
struct BundledWorkflowContractTests {

    private static func template(_ name: String) throws -> Template {
        try #require(TeamSeeder.loadBundled(name), "\(name)")
    }

    private static func codeSource(_ name: String, node id: String) throws -> String {
        let def = try #require(try template(name).workflow, "\(name)")
        let node = try #require(def.node(id), "\(name)/\(id)")
        guard case .code(let spec) = node.kind else {
            Issue.record("\(name)/\(id) is not a code step")
            return ""
        }
        return spec.source
    }

    private static func runCode(_ name: String, node id: String, input: JSONValue) async throws -> JSONValue {
        let result = try await CodeNodeExecutor.run(
            source: try codeSource(name, node: id), input: input,
            grants: CodeNodeGrants(allowedHosts: [], secrets: [:], workspace: nil),
            timeout: 10, memoryLimitMB: CodeNodeExecutor.defaultMemoryLimitMB,
            fetcher: { _ in throw URLError(.notConnectedToInternet) })
        return result.output
    }

    private static func decode(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    // MARK: - Error phrases

    /// Builder's git steps tell the writing model which tool error to look
    /// for. The phrase must appear in what the folder tools really return.
    @Test
    func builderNoFolderPhrase_matchesTheToolMessage() throws {
        let phrase = "no working folder is selected"
        #expect(FolderToolHelpers.noActiveFolderMessage.lowercased().contains(phrase))
        for name in ["default-workflow-repo-digest", "prepared-ask-builder-uncommitted", "prepared-ask-builder-week"] {
            let def = try #require(try Self.template(name).workflow, "\(name)")
            let instructions = def.nodes.compactMap { node -> String? in
                if case .inference(let spec) = node.kind { return spec.instructions }
                return nil
            }
            #expect(instructions.contains { $0.contains(phrase) }, "\(name)")
        }
    }

    // MARK: - Graph and arguments

    @Test
    func everyBundledWorkflow_passesTheStrictValidator() throws {
        for (name, template) in try BundledTeamReferenceTests.bundledWorkflowResources() {
            let def = try #require(template.workflow, "\(name)")
            let issues = WorkflowValidator.validate(def, allowPlaceholders: false)
            #expect(issues.isEmpty, "\(name): \(issues.map(\.message))")
        }
    }

    /// Each tool step binds only fields its tool's published output schema
    /// lists, and none leaves `output_schema` as `{}` for a tool that
    /// publishes nothing.
    @Test
    func everyBundledWorkflow_readsOnlyFieldsItsToolsReturn() throws {
        for (name, template) in try BundledTeamReferenceTests.bundledWorkflowResources() {
            let def = try #require(template.workflow, "\(name)")
            let warnings = WorkflowValidator.warnings(def, toolOutputSchema: WorkflowToolCatalog.publishedOutputSchema)
                .filter { $0.message.contains("output schema") || $0.message.contains("returns no") }
            #expect(warnings.isEmpty, "\(name): \(warnings.map(\.message))")
        }
    }

    @Test
    func everyBundledToolStep_sendsOnlyArgumentsItsToolDeclares_andEveryRequiredOne() throws {
        FolderToolManager.shared.ensureFolderToolsRegistered()
        for (name, template) in try BundledTeamReferenceTests.bundledWorkflowResources() {
            for (node, spec) in BundledTeamReferenceTests.toolSteps(template) {
                let schema = try #require(
                    ToolRegistry.shared.parametersForTool(name: spec.tool.name)?.objectValue,
                    "\(name)/\(node.id): \(spec.tool.name) is not a registered tool")
                let declared = Set(schema["properties"]?.objectValue?.keys.map { $0 } ?? [])
                let required = Set((schema["required"]?.arrayValue ?? []).compactMap(\.stringValue))
                let sent = node.input.fieldNames
                #expect(
                    sent.isSubset(of: declared),
                    "\(name)/\(node.id) sends \(sent.subtracting(declared).sorted()) to \(spec.tool.name)")
                #expect(
                    required.isSubset(of: sent),
                    "\(name)/\(node.id) leaves out \(required.subtracting(sent).sorted()) for \(spec.tool.name)")
            }
        }
    }

    // MARK: - Code steps on real result shapes

    /// `web_search` per query, collected by the map: the pages to open
    /// alternate between the queries' results, a repeated URL is opened
    /// once, at most five are opened, and a failed query's error loses its
    /// "tool failed (kind):" prefix.
    @Test
    func researchBrief_picksPagesAcrossTheQueries_andKeepsTheSearchErrors() async throws {
        let search = try Self.decode(
            """
            {"count": 2, "failed": [{"index": 2, "error": "web_search failed (not_found): No results from any search provider. Try a broader query."}],
             "items": [
               {"query": "q1", "results": [
                 {"url": "https://a.test/1", "title": "A1", "snippet": "a one"},
                 {"url": "https://a.test/2", "title": "A2", "snippet": "a two"},
                 {"url": "https://a.test/3", "title": "A3", "snippet": "a three"},
                 {"url": "https://a.test/4", "title": "A4", "snippet": "a four"}]},
               {"query": "q2", "results": [
                 {"url": "https://a.test/1", "title": "dup", "snippet": "dup"},
                 {"url": "https://b.test/1", "title": "B1", "snippet": "b one"}]},
               null]}
            """)
        let out = try await Self.runCode(
            "default-workflow-research-brief", node: "pick", input: .object(["search": search]))
        let targets = try #require(out.objectValue?["targets"]?.arrayValue)
        #expect(
            targets.compactMap { $0.objectValue?["url"]?.stringValue }
                == ["https://a.test/1", "https://a.test/2", "https://b.test/1", "https://a.test/3", "https://a.test/4"])
        #expect(targets.first?.objectValue?["snippet"] == .string("a one"))
        #expect(
            out.objectValue?["errors"]
                == .array([.string("No results from any search provider. Try a broader query.")]))
    }

    /// `search_and_extract` per picked page: an opened page carries its
    /// `markdown`; a page that could not be opened, whether its call failed
    /// or it came back unread, keeps its search snippet.
    @Test
    func researchBrief_readsOpenedPages_andFallsBackToTheSnippet() async throws {
        let targets = try Self.decode(
            """
            [{"url": "https://a.test/1", "title": "One", "snippet": "short one"},
             {"url": "https://b.test/2", "title": "Two", "snippet": "only a snippet"},
             {"url": "https://c.test/3", "title": "Three", "snippet": "blocked"},
             {"url": "https://d.test/4", "title": "Four", "snippet": ""}]
            """)
        let extract = try Self.decode(
            """
            {"count": 3, "failed": [{"index": 2, "error": "search_and_extract failed (execution_error): No page content"}],
             "items": [
               {"mode": "direct_url", "results": [{"url": "https://a.test/1", "title": "One, full", "extracted": true,
                 "markdown": "# One\\nThe full page.", "extract_status": "ok"}]},
               {"mode": "direct_url", "results": [{"url": "https://b.test/2", "extracted": false, "extract_status": "challenge"}]},
               null, null]}
            """)
        let out = try await Self.runCode(
            "default-workflow-research-brief", node: "pages",
            input: .object(["targets": targets, "errors": .array([]), "extract": extract]))
        let pages = try #require(out.objectValue?["pages"]?.arrayValue)
        #expect(pages.count == 3, "a page with neither text nor snippet is left out")
        #expect(pages[0].objectValue?["text"] == .string("# One\nThe full page."))
        #expect(pages[0].objectValue?["title"] == .string("One, full"))
        #expect(pages[0].objectValue?["read"] == .bool(true))
        #expect(pages[1].objectValue?["text"] == .string("only a snippet"))
        #expect(pages[1].objectValue?["read"] == .bool(false))
        #expect(pages[2].objectValue?["text"] == .string("blocked"))
        #expect(out.objectValue?["search_problem"] == .string(""), "findings exist, so there is no problem to report")
    }

    /// With no pages at all, the note's text is the search's own error, not
    /// advice a model makes up.
    @Test
    func researchBrief_withNothingFound_reportsTheFirstSearchError() async throws {
        let error = "No results from any search provider. Try a broader query."
        let out = try await Self.runCode(
            "default-workflow-research-brief", node: "pages",
            input: .object([
                "targets": .array([]), "errors": .array([.string(error)]),
                "extract": .object(["items": .array([]), "count": .number(0), "failed": .array([])]),
            ]))
        #expect(out.objectValue?["pages"] == .array([]))
        #expect(out.objectValue?["search_problem"] == .string("The web search did not work: " + error))
        let instructions = try #require(
            try Self.template("default-workflow-research-brief").workflow?.node("write").flatMap { node -> String? in
                guard case .inference(let spec) = node.kind else { return nil }
                return spec.instructions
            })
        #expect(!instructions.contains("Settings"), "the writer is never handed a fix to repeat")
    }

    /// The sources are the read pages the note cites, in the order cited, so
    /// a URL the model made up never lands in the list.
    @Test
    func researchBrief_listsTheReadPagesTheNoteCites_inOrder() async throws {
        let pages: JSONValue = .array(
            ["https://a.test/1/", "https://b.test/2", "https://c.test/3"].map { .object(["url": .string($0)]) })
        let note = "Short answer [https://B.test/2]. More [https://a.test/1]. Again [https://b.test/2]. [https://x.test]"
        let out = try await Self.runCode(
            "default-workflow-research-brief", node: "sources", input: .object(["note": .string(note), "pages": pages]))
        #expect(out.objectValue?["sources"] == .array([.string("https://b.test/2"), .string("https://a.test/1/")]))
        let none = try await Self.runCode("default-workflow-research-brief", node: "sources", input: .object([:]))
        #expect(none.objectValue?["sources"] == .array([]))
    }

    /// `mail_list` returns headers with camelCase `mailboxPath`; automated
    /// senders are left out and at most five are read.
    @Test
    func mailSteps_pickPeopleByIdAndMailbox_andTrimTheBodies() async throws {
        let messages: [JSONValue] = (0..<7).map { i in
            .object([
                "id": .string("<m\(i)@acme.test>"), "subject": .string("S\(i)"),
                "sender": .string("Person \(i) <p\(i)@acme.test>"), "dateReceived": .string("2026-11-05T09:00:00Z"),
                "isRead": .bool(false), "isFlagged": .bool(false), "mailboxPath": .string("Work/INBOX"),
            ])
        }
        let automated: JSONValue = .object([
            "id": .string("<n@x.test>"), "subject": .string("Weekly"), "sender": .string("noreply@x.test"),
            "mailboxPath": .string("INBOX"),
        ])
        let unfiled: JSONValue = .object(["id": .string("<u@acme.test>"), "sender": .string("Una <u@acme.test>")])
        let body = String(repeating: "word  \n", count: 400)

        for name in ["default-workflow-mail-triage", "prepared-ask-courier-reply"] {
            let picked = try await Self.runCode(
                name, node: "pick",
                input: .object(["mail": .object(["messages": .array([automated, unfiled] + messages)])]))
            let items = try #require(picked.objectValue?["items"]?.arrayValue, "\(name)")
            #expect(items.count == 5, "\(name)")
            #expect(
                items.first == .object(["id": .string("<u@acme.test>"), "mailbox_path": .string("INBOX")]), "\(name)")
            #expect(items[1].objectValue?["mailbox_path"] == .string("Work/INBOX"), "\(name)")
            #expect(!items.contains { $0.objectValue?["id"] == .string("<n@x.test>") }, "\(name) skips noreply")

            let read: JSONValue = .object([
                "message": .object([
                    "id": .string("<m0@acme.test>"), "sender": .string("Person 0"), "subject": .string("S0"),
                    "content": .string(body), "attachments": .array([]),
                ])
            ])
            let trimmed = try await Self.runCode(
                name, node: "trim",
                input: .object([
                    "bodies": .object(["items": .array([read]), "count": .number(1), "failed": .array([])])
                ]))
            let excerpts = try #require(trimmed.objectValue?["excerpts"]?.arrayValue, "\(name)")
            #expect(excerpts.count == 1, "\(name)")
            let excerpt = try #require(excerpts.first?.objectValue?["excerpt"]?.stringValue, "\(name)")
            #expect(excerpt.count == 1200, "\(name)")
            #expect(!excerpt.contains("\n") && !excerpt.contains("  "), "\(name)")
        }
    }

    @Test
    func meetingPrep_saysNotFound_onAnEmptyCalendar() async throws {
        let empty = try await Self.runCode(
            "default-workflow-meeting-prep", node: "who",
            input: .object(["events": .object(["events": .array([])])]))
        #expect(empty.objectValue?["found"] == .bool(false))

        let event = try await Self.runCode(
            "default-workflow-meeting-prep", node: "who",
            input: .object([
                "events": .object([
                    "events": .array([
                        .object([
                            "title": .string("Acme renewal"),
                            "attendees": .array([.object(["name": .string("Dana Lee")])]),
                        ])
                    ])
                ])
            ]))
        #expect(event.objectValue?["found"] == .bool(true))
        #expect(event.objectValue?["title"] == .string("Acme renewal"))
        #expect(event.objectValue?["person"] == .string("Dana Lee"))
    }

    /// The edges skip both searches when there is no event.
    @Test
    func meetingPrep_searchesOnlyWhenAnEventWasFound() throws {
        let def = try #require(try Self.template("default-workflow-meeting-prep").workflow)
        for target in ["notes", "mail"] {
            let edge = try #require(def.edges.first { $0.from == "who" && $0.to == target })
            #expect(edge.when?.evaluate(.object(["found": .bool(false)])) == false, "\(target)")
            #expect(edge.when?.evaluate(.object(["found": .bool(true)])) == true, "\(target)")
        }
        #expect(def.edges.contains { $0.from == "who" && $0.to == "prep" })
        #expect(def.node("prep")?.join == .any)
    }

    @Test
    func gitWeekSteps_sendAnISOTimeSevenDaysBack() async throws {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let week: TimeInterval = 7 * 86400
        for name in ["prepared-ask-builder-week", "default-workflow-repo-digest"] {
            let before = Date()
            let out = try await Self.runCode(name, node: "range", input: .object([:]))
            let after = Date()
            let since = try #require(out.objectValue?["since"]?.stringValue, "\(name)")
            let date = try #require(iso.date(from: since), "\(name): \(since)")
            #expect(date >= before.addingTimeInterval(-week - 1), "\(name)")
            #expect(date <= after.addingTimeInterval(-week + 1), "\(name)")
        }
    }

    @Test
    func newDownload_keepsOnlyNamedFiles_andAtMostEight() async throws {
        let files: [JSONValue] = [.string(""), .number(3)] + (0..<10).map { .string("file\($0).pdf") }
        let out = try await Self.runCode(
            "default-workflow-new-download", node: "pick", input: .object(["files": .array(files)]))
        let picked = try #require(out.objectValue?["files"]?.arrayValue)
        #expect(picked.count == 8)
        #expect(picked.first == .string("file0.pdf"))
        let none = try await Self.runCode("default-workflow-new-download", node: "pick", input: .object([:]))
        #expect(none.objectValue?["files"] == .array([]))
    }

    // MARK: - Starter widgets

    static let starterWidgetWorkflows = [
        "default-workflow-morning-brief", "default-workflow-mail-triage", "default-workflow-meeting-prep",
        "default-workflow-new-download", "default-workflow-end-of-day", "default-workflow-repo-digest",
        "default-workflow-research-brief",
    ]

    /// Each default workflow carries a widget that reads, reads only
    /// fields its output schema has, has an invented sample in that shape,
    /// and sits at the size the board seeds it at.
    @Test
    func defaultWorkflows_carryAWidgetThatFitsTheirOutput() throws {
        for name in Self.starterWidgetWorkflows {
            let template = try Self.template(name)
            let def = try #require(template.workflow, "\(name)")
            let widget = try #require(def.widgets.first, "\(name) has no widget")
            #expect(def.widgets.count == 1, "\(name)")
            #expect(widget.isDrawable, "\(name)")
            #expect(widget.sample != nil, "\(name)")
            #expect(widget.icon != nil, "\(name)")
            let issues = WidgetValidator.issues(def)
            #expect(issues.isEmpty, "\(name): \(issues.map(\.message))")
            #expect(template.formatVersion == 7, "\(name)")
        }
        let full = try #require(try Self.template("default-workflow-new-download").workflow?.widgets.first)
        #expect(full.size == .full)
        let half = try #require(try Self.template("default-workflow-mail-triage").workflow?.widgets.first)
        #expect(half.size == .half)
    }

    /// The widgets' counts come from the tools' own results, never the writer.
    @Test
    func endOfDay_countsTheDayFromTheCalendarAndReminders() async throws {
        let today = try Self.decode(#"{"events": [{"title": "Standup"}, {"title": "Offsite", "isAllDay": true}], "count": 2}"#)
        let due = try Self.decode(
            #"{"reminders": [{"title": " Book dentist ", "dueDate": "2026-12-03T12:00:00-08:00"}, {"title": "Done", "isCompleted": true}, {"title": ""}]}"#)
        let tomorrow = try Self.decode(
            #"{"events": [{"title": "Design review", "start": "2026-12-04T13:00:00-08:00", "location": " 4B "}]}"#)
        let out = try #require(
            try await Self.runCode(
                "default-workflow-end-of-day", node: "tally",
                input: .object(["today": today, "due": due, "tomorrow": tomorrow])
            ).objectValue)
        #expect(out["meetings"] == .number(2))
        #expect(out["carry_over_count"] == .number(1))
        #expect(out["carry_over"] == .array([.object(["title": .string("Book dentist"), "due_at": .string("2026-12-03T12:00:00-08:00")])]))
        #expect(out["has_tomorrow"] == .bool(true))
        #expect(out["tomorrow"]?.objectValue?["location"] == .string("4B"))

        let quiet = try #require(
            try await Self.runCode("default-workflow-end-of-day", node: "tally", input: .object([:])).objectValue)
        #expect(quiet["meetings"] == .number(0))
        #expect(quiet["has_tomorrow"] == .bool(false))
    }

    @Test
    func repoDigest_countsTheWeeksCommitsAndUncommittedFiles() async throws {
        let log = """
            a1b2c3d 2026-12-02 Alex Kim
                Read CSV headers in any order
             Sources/Importer.swift | 12 ++++++------
            e4f5a6b 2026-12-01 Priya Shah
                Fix the save button
            """
        let status = """
            On branch main
            Changes not staged for commit:
            \tmodified:   Sources/Importer.swift
            Untracked files:
            \tNotes.md
            """
        let out = try #require(
            try await Self.runCode(
                "default-workflow-repo-digest", node: "tally",
                input: .object(["week": .object(["text": .string(log)]), "status": .object(["text": .string(status)])])
            ).objectValue)
        #expect(out["ready"] == .bool(true))
        #expect(out["commit_count"] == .number(2))
        #expect(out["uncommitted"] == .number(2))
        #expect(out["branch"] == .string("main"))
        #expect(out["commits"]?.arrayValue?.first == .object([
            "subject": .string("Read CSV headers in any order"), "author": .string("Alex Kim"), "date": .string("2026-12-02"),
        ]))

        let noFolder = try #require(
            try await Self.runCode(
                "default-workflow-repo-digest", node: "tally",
                input: .object(["status": .object(["error": .string("No working folder")])])
            ).objectValue)
        #expect(noFolder["ready"] == .bool(false), "the counts stay hidden without a folder")
        #expect(noFolder["commit_count"] == .number(0))
    }

    /// The writer returns only judgment by number; names, counts and dates
    /// come from the mail itself.
    @Test
    func mailTriage_numbersTheMail_andBuildsTheGroupsFromIt() async throws {
        let mail = try Self.decode(
            """
            {"messages": [
              {"id": "<a@x.test>", "sender": "Legal Team <legal@acme.test>", "subject": "Contract", "dateReceived": "2026-12-02T09:00:00-08:00"},
              {"id": "<b@x.test>", "sender": "news@example.test", "subject": "Weekly", "dateReceived": "2026-12-01T07:00:00-08:00"},
              {"id": "<c@x.test>", "sender": "\\"Dana Lee\\" <dana@acme.test>", "subject": "Lunch?", "dateReceived": "2026-12-01T12:00:00-08:00"}
            ], "count": 3}
            """)
        let numbered = try await Self.runCode(
            "default-workflow-mail-triage", node: "number",
            input: .object([
                "mail": mail,
                "excerpts": .array([.object(["id": .string("<a@x.test>"), "excerpt": .string("Please sign by Friday.")])]),
            ]))
        let messages = try #require(numbered.objectValue?["messages"]?.arrayValue)
        #expect(messages.count == 3)
        #expect(messages[0].objectValue?["n"] == .number(1))
        #expect(messages[0].objectValue?["from"] == .string("Legal Team"))
        #expect(messages[0].objectValue?["excerpt"] == .string("Please sign by Friday."))
        #expect(messages[1].objectValue?["from"] == .string("news@example.test"))
        #expect(messages[2].objectValue?["from"] == .string("Dana Lee"))

        let sorted = try Self.decode(
            """
            [{"n": 1, "group": "needs_reply", "why": "Asks for a signature"},
             {"n": 1, "group": "can_wait", "why": "a second entry for the same message"},
             {"n": 2, "group": "can_wait", "why": "Newsletter"},
             {"n": 9, "group": "needs_reply", "why": "no such message"},
             {"n": 3, "group": "elsewhere", "why": "not a group"}]
            """)
        let groups = try await Self.runCode(
            "default-workflow-mail-triage", node: "groups",
            input: .object(["messages": .array(messages), "sorted": sorted]))
        let out = try #require(groups.objectValue)
        #expect(out["unread"] == .number(3))
        #expect(out["needs_reply_count"] == .number(1))
        #expect(
            out["needs_reply"]
                == .array([
                    .object([
                        "from": .string("Legal Team"), "subject": .string("Contract"),
                        "why": .string("Asks for a signature"), "received_at": .string("2026-12-02T09:00:00-08:00"),
                    ])
                ]))
        #expect(out["can_wait"]?.arrayValue?.count == 1)
        #expect(out["for_information"] == .array([]))
        #expect(out["for_information_count"] == .number(0))
        #expect(out["can_wait_count"] == .number(1))
        let def = try #require(try Self.template("default-workflow-mail-triage").workflow)
        #expect(JSONSchemaValidator.validate(groups, against: def.outputSchema).isEmpty)
    }

    @Test
    func morningBrief_laysOutTheDay_andSaysWhenMailWasNotChecked() async throws {
        let events = try Self.decode(
            """
            {"events": [
              {"title": "Investor call", "start": "2026-12-02T14:00:00-08:00", "location": " Zoom "},
              {"title": "Offsite", "start": "2026-12-02T00:00:00-08:00", "isAllDay": true}
            ], "count": 2}
            """)
        let due = try Self.decode(
            """
            {"reminders": [
              {"id": "r1", "title": "Renew passport", "dueDate": "2026-12-02T23:00:00-08:00"},
              {"id": "r2", "title": "Done already", "isCompleted": true}
            ], "count": 2}
            """)
        let mail = try Self.decode(#"{"messages": [{"id": "<m@x.test>", "sender": "Sam <sam@x.test>", "subject": "Notes"}], "count": 1}"#)
        let day = try await Self.runCode(
            "default-workflow-morning-brief", node: "agenda",
            input: .object(["events": events, "due": due, "mail": mail]))
        let out = try #require(day.objectValue)
        #expect(out["events"]?.arrayValue?.first == .object([
            "title": .string("Investor call"), "starts_at": .string("2026-12-02T14:00:00-08:00"), "location": .string("Zoom"),
        ]))
        #expect(out["events"]?.arrayValue?.last?.objectValue?["starts_at"] == .string(""), "an all-day event has no time")
        #expect(out["due"] == .array([.object(["title": .string("Renew passport"), "due_at": .string("2026-12-02T23:00:00-08:00")])]))
        #expect(out["mail"] == .array([.object(["n": .number(1), "from": .string("Sam"), "subject": .string("Notes")])]))
        #expect(out["mail_checked"] == .bool(true))
        #expect(out["events_count"] == .number(2))
        #expect(out["due_count"] == .number(1))

        let unchecked = try await Self.runCode(
            "default-workflow-morning-brief", node: "agenda",
            input: .object(["events": events, "due": due, "mail": .object(["error": .string("Mail is not allowed")])]))
        #expect(unchecked.objectValue?["mail_checked"] == .bool(false))
        #expect(unchecked.objectValue?["mail"] == .array([]))

        let replies = try await Self.runCode(
            "default-workflow-morning-brief", node: "replies",
            input: .object(["mail": out["mail"] ?? .null, "picked": .array([.number(1), .number(7)])]))
        #expect(replies.objectValue?["needs_reply"] == .array([.object(["from": .string("Sam"), "subject": .string("Notes")])]))
        #expect(replies.objectValue?["needs_reply_count"] == .number(1))
    }

    @Test
    func meetingPrep_returnsTheEventsFacts_withoutTheUser() async throws {
        let found = try await Self.runCode(
            "default-workflow-meeting-prep", node: "who",
            input: .object([
                "events": try Self.decode(
                    """
                    {"events": [{"title": "Design review", "start": "2026-12-02T15:30:00-08:00", "end": "2026-12-02T16:00:00-08:00",
                      "location": "Room 4", "attendees": [{"name": "Me", "isCurrentUser": true}, {"name": "Priya"}, {"email": "sam@x.test"},
                      {"name": "Ana"}, {"name": "Lee"}]}]}
                    """)
            ]))
        let event = try #require(found.objectValue?["event"]?.objectValue)
        #expect(event["title"] == .string("Design review"))
        #expect(event["starts_at"] == .string("2026-12-02T15:30:00-08:00"))
        #expect(event["location"] == .string("Room 4"))
        #expect(event["people"] == .string("Priya, sam@x.test, Ana and 1 more"))
        #expect(found.objectValue?["person"] == .string("Priya"))

        let none = try await Self.runCode(
            "default-workflow-meeting-prep", node: "who", input: .object(["events": .object(["events": .array([])])]))
        #expect(
            none.objectValue?["event"]
                == .object([
                    "title": .string(""), "starts_at": .string(""), "ends_at": .string(""), "location": .string(""),
                    "people": .string(""),
                ]))
    }

    @Test
    func newDownload_describesThePickedFiles_orTheNewestInTheListing() async throws {
        let picked = try await Self.runCode(
            "default-workflow-new-download", node: "candidates",
            input: .object([
                "files": .array([.string("/Users/u/Downloads/Lease.pdf"), .string("IMG_1.heic")]),
                "contents": try Self.decode(#"{"items": [{"kind": "file", "content": "Residential  lease\n for 12 Elm"}, null], "count": 1}"#),
                "listing": .object(["error": .string("not allowed")]),
            ]))
        let files = try #require(picked.objectValue?["files"]?.arrayValue)
        #expect(files.map { $0.objectValue?["name"] } == [.string("Lease.pdf"), .string("IMG_1.heic")])
        #expect(files[0].objectValue?["excerpt"] == .string("Residential lease for 12 Elm"))
        #expect(files[0].objectValue?["read"] == .bool(true))
        #expect(files[1].objectValue?["read"] == .bool(false))
        #expect(picked.objectValue?["listing_failed"] == .bool(false))

        let listed = try await Self.runCode(
            "default-workflow-new-download", node: "candidates",
            input: .object([
                "files": .array([]), "contents": .object(["items": .array([])]),
                "listing": try Self.decode(
                    #"{"kind": "directory", "entries": [{"name": "a.pdf", "path": "a.pdf", "type": "file"}, {"name": "Old", "path": "Old", "type": "directory"}]}"#),
            ]))
        #expect(listed.objectValue?["files"] == .array([.object([
            "n": .number(1), "name": .string("a.pdf"), "path": .string("a.pdf"), "excerpt": .string(""), "read": .bool(false),
        ])]))

        let rows = try await Self.runCode(
            "default-workflow-new-download", node: "rows",
            input: .object([
                "files": .array(files), "listing_failed": .bool(false),
                "suggested": try Self.decode(
                    #"[{"n": 1, "kind": "Lease", "suggested_name": "Lease-12-Elm.pdf", "suggested_folder": "Home/Lease"}, {"n": 5, "kind": "x", "suggested_name": "x", "suggested_folder": "x"}]"#),
            ]))
        let out = try #require(rows.objectValue)
        #expect(out["files"]?.arrayValue?.count == 1, "a file the writer left out has no row, and a made-up number none")
        #expect(out["files"]?.arrayValue?.first?.objectValue?["path"] == .string("/Users/u/Downloads/Lease.pdf"))
        #expect(out["note"] == .string("Suggestions only. Nothing was moved or renamed."))

        let unreadable = try await Self.runCode(
            "default-workflow-new-download", node: "rows",
            input: .object(["files": .array([]), "listing_failed": .bool(true), "suggested": .array([])]))
        #expect(unreadable.objectValue?["note"]?.stringValue?.hasPrefix("Downloads could not be read.") == true)
        let def = try #require(try Self.template("default-workflow-new-download").workflow)
        #expect(JSONSchemaValidator.validate(rows, against: def.outputSchema).isEmpty)
    }

    // MARK: - git_log

    @Test
    func gitLogArguments_capTheCount_andAddSinceAndStatOnlyWhenAsked() {
        let base = ["log", "--no-color", "--date=short", "--pretty=format:%h %ad %an%n    %s", "-n"]
        #expect(GitLogTool.arguments(since: nil, limit: nil, stat: false) == base + ["30"])
        #expect(GitLogTool.arguments(since: "  ", limit: 0, stat: false) == base + ["1"])
        #expect(
            GitLogTool.arguments(since: "2026-11-01T00:00:00.000Z", limit: 500, stat: true)
                == base + ["200", "--since=2026-11-01T00:00:00.000Z", "--stat=100"])
    }

    @Test
    func gitLog_readsARealRepository_andSaysWhenThereAreNoCommits() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("gitlog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        func git(_ args: String...) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", repo.path] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
        }
        try git("init", "-q")
        let tool = GitLogTool(rootPath: repo)
        let empty = try await tool.execute(argumentsJSON: "{}")
        #expect(empty.contains("No commits yet"), "\(empty)")

        try "hello\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git("add", "a.txt")
        try git("-c", "user.name=Dana", "-c", "user.email=d@x.test", "commit", "-q", "-m", "Add greeting")
        let log = try await tool.execute(argumentsJSON: #"{"since": "7 days ago", "stat": true}"#)
        #expect(log.contains("Add greeting"), "\(log)")
        #expect(log.contains("Dana"), "\(log)")
        #expect(log.contains("a.txt"), "--stat lists the file: \(log)")
    }
}
