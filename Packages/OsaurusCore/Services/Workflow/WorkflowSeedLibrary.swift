//
//  WorkflowSeedLibrary.swift
//  osaurus
//
//  Debug builds only. With `OSAURUS_SEED_WORKFLOWS=1` and `OSAURUS_TEST_ROOT` in the scheme,
//  launch fills that root once with a library big enough to judge the Workflows redesign:
//  40+ workflows across collections, pins, tags, agent access, store installs, an
//  update, a workflow that needs setup, automations, five weeks of run history with every
//  outcome and starter, and drafts in each state. A second pass (`decorate`, its own marker,
//  so a root seeded before it gets it too) files workflows into collections, marks a few as
//  from a file, and records the automation fires behind automated runs, so failed
//  automations show in Needs Attention. Steps only wait or ask, so running one
//  touches nothing. A seeded root holds every automation: nothing fires on its own there
//  (`holdsAutomations`, checked in `EventManager.submit`). Refuses to touch `~/.osaurus`.
//  KEEP: how the library redesign is reviewed in Xcode.
//

#if DEBUG

    import Foundation
    import os

    @MainActor
    enum WorkflowSeedLibrary {
        nonisolated static let markerName = ".workflow-seed-v1"
        private static let log = Logger(subsystem: "ai.osaurus", category: "workflow.seed")

        // MARK: - Gate

        /// The test root to seed, or nil when this launch must not seed or hold: no
        /// `OSAURUS_TEST_ROOT`, or one that resolves to the real `~/.osaurus`.
        nonisolated static var testRoot: URL? {
            guard
                let raw = ProcessInfo.processInfo.environment["OSAURUS_TEST_ROOT"]?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty
            else { return nil }
            let root = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
            let real = OsaurusPaths.defaultInstanceRoot().standardizedFileURL.resolvingSymlinksInPath()
            guard root.path != real.path, !root.path.hasPrefix(real.path + "/") else { return nil }
            return root
        }

        nonisolated static var isAsked: Bool {
            ProcessInfo.processInfo.environment["OSAURUS_SEED_WORKFLOWS"] == "1"
        }

        /// No automation fires on its own in a root that is being or has been seeded.
        nonisolated static var holdsAutomations: Bool { SeedGate.holds }

        static func seedIfAsked() {
            guard isAsked else { return }
            guard let root = testRoot else {
                log.error("OSAURUS_SEED_WORKFLOWS needs an OSAURUS_TEST_ROOT other than ~/.osaurus; not seeding")
                return
            }
            let marker = root.appendingPathComponent(markerName)
            let decorated = root.appendingPathComponent(decorationMarkerName)
            let fm = FileManager.default
            guard !fm.fileExists(atPath: marker.path) || !fm.fileExists(atPath: decorated.path) else { return }
            Task { @MainActor in
                // Automations made before the launch load would be dropped by it.
                await EventManager.shared.awaitLoaded()
                if !fm.fileExists(atPath: marker.path) {
                    let summary = seed()
                    try? Data(summary.utf8).write(to: marker, options: .atomic)
                    log.notice("seeded the workflow library: \(summary, privacy: .public)")
                }
                let summary = await decorate()
                try? Data(summary.utf8).write(to: decorated, options: .atomic)
                log.notice("decorated the workflow library: \(summary, privacy: .public)")
            }
        }

        // MARK: - Collections, origins and automation fires

        /// Added after the first seed, so a root seeded before it gets it on its own.
        nonisolated static let decorationMarkerName = ".workflow-seed-v2"

        /// Workflows filed into each collection, by name. "Someday" stays empty.
        static let collectionPlan: [(name: String, glyph: String, color: WorkflowColor, members: [String])] = [
            (
                "Daily Routine", "sun.max", .orange,
                ["Daily Brief", "End of Day Recap", "Inbox Sorter", "Standup Notes", "Meeting Brief", "Weekly Review"]
            ),
            (
                "Finance", "dollarsign.circle", .green,
                ["Receipt Bookkeeping", "Invoices to a Spreadsheet", "Stripe to Notion", "Slack Expense Bot"]
            ),
            ("Clients", "person.2", .blue, ["Client Onboarding", "Kickoff Agenda", "Meeting Action Items"]),
            (
                "Images & Design", "photo.on.rectangle", .pink,
                ["Product Hero Shots", "Hairstyle Imagination Studio", "LinkedIn Headshot Studio", "Brand Color Check",
                 "Ad Concepts to Images"]
            ),
            ("Someday", "tray", .gray, []),
        ]

        /// Seeded workflows that came in as a file someone sent.
        static let fromFile = ["CSV Check", "Release Notes", "Contract Review"]

        /// Files workflows into collections, marks a few as from a file, and records the
        /// automation fire behind each run an automation started, so a failed automation
        /// reads as failed in the library and Needs Attention. Safe to run again.
        @discardableResult
        static func decorate() async -> String {
            let installed = InstalledWorkflowStore.shared
            let collections = WorkflowCollectionStore.shared
            installed.reload()
            let byName = Dictionary(installed.workflows.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

            var filed = 0
            for plan in collectionPlan {
                let collection =
                    collections.collections.first { $0.name == plan.name }
                    ?? collections.create(name: plan.name, glyph: plan.glyph, color: plan.color)
                let ids = Set(plan.members.compactMap { byName[$0]?.id })
                installed.setCollection(collection.id, ids: ids)
                filed += ids.count
            }

            for name in fromFile {
                guard var workflow = byName[name], workflow.origin != .file else { continue }
                workflow.origin = .file
                try? installed.save(workflow)
            }

            WorkflowRunStore.shared.flushPendingWrites()
            let events = EventManager.shared
            var fires = 0
            for workflow in installed.workflows {
                let automations = events.events(forWorkflowID: workflow.id)
                guard !automations.isEmpty else { continue }
                let runs = await WorkflowRunStore.shared.loadRuns(workflowID: workflow.id, limit: 80, includeTests: false)
                for run in runs.sorted(by: { $0.startedAt < $1.startedAt }) {
                    guard run.caller.kind == .event, let eventID = run.caller.eventID,
                        let event = automations.first(where: { $0.id == eventID }),
                        let status = fireStatus(run.status)
                    else { continue }
                    events.write(
                        EventRun(
                            eventId: event.id, eventName: event.name, sourceKind: event.sourceKind,
                            actionKind: event.action.kind, firedAt: run.startedAt, status: status,
                            reason: run.status == .needsSetup ? "needs_setup" : nil, workflowRunId: run.id,
                            startedAt: run.startedAt, finishedAt: run.finishedAt, error: run.error?.reason))
                    fires += 1
                }
            }
            return "\(collectionPlan.count) collections, \(filed) workflows filed, \(fromFile.count) from a file, \(fires) automation fires"
        }

        private static func fireStatus(_ status: WorkflowRunStatus) -> EventRunStatus? {
            switch status {
            case .completed: return .succeeded
            case .failed, .needsSetup: return .failed
            case .cancelled: return .cancelled
            case .running, .awaitingUser: return nil
            }
        }

        // MARK: - Seeding

        @discardableResult
        static func seed(now: Date = Date()) -> String {
            var rng = SeedRandom(seed: 0x5EED_1B2A)
            var installedCount = 0
            var runCount = 0
            var byName: [String: InstalledWorkflow] = [:]

            // Added weeks ago, so nothing seeded wears the sidebar's New mark.
            func added(_ index: Int) -> Date { now.addingTimeInterval(-Double(36 + index * 2) * 86_400) }

            for (index, template) in TeamSeeder.bundledDefaultWorkflows().enumerated() {
                if var installed = try? InstalledWorkflowStore.shared.install(template, bindings: InstallBindings()) {
                    installed.createdAt = added(index)
                    try? InstalledWorkflowStore.shared.save(installed)
                    installedCount += 1
                    byName[installed.name] = installed
                }
            }

            for (index, entry) in catalog.enumerated() {
                do {
                    let installed = try install(entry, added: added(index))
                    installedCount += 1
                    byName[entry.name] = installed
                    let event = entry.trigger.map { createAutomation($0, for: installed) }
                    for run in history(entry, installed: installed, event: event, now: now, rng: &rng) {
                        WorkflowRunStore.shared.record(run)
                        runCount += 1
                    }
                } catch {
                    log.error(
                        "seed workflow \(entry.name, privacy: .public) not installed: \(String(describing: error))"
                    )
                }
            }

            let draftCount = seedDrafts(editing: byName["Daily Brief"], now: now, rng: &rng)
            return "\(installedCount) workflows, \(runCount) runs, \(draftCount) drafts"
        }

        private static func install(_ entry: Entry, added: Date) throws -> InstalledWorkflow {
            let store = InstalledWorkflowStore.shared
            let definition = try entry.definition()
            let issues = WorkflowValidator.validate(definition, allowPlaceholders: false)
            guard issues.isEmpty else { throw SeedError.invalid(issues.map(\.message).joined(separator: "; ")) }
            let template = Template(name: entry.name, summary: entry.summary, payload: .workflow(definition))
            let saved = try TemplateStore.shared.save(template, changelog: "Seeded for library review.")
            var installed = try store.install(saved, bindings: InstallBindings())
            installed.createdAt = added
            installed.orchestratorVisible = entry.agentsCanStart
            installed.tags = InstalledWorkflow.normalizedTags(entry.tags)
            if entry.pinned {
                installed.isPinned = true
                installed.pinnedAt = Date()
            }
            if let listing = entry.storeListing { installed.source = InstalledWorkflow.Source(registryID: listing) }
            // What a run that stopped on the missing key leaves behind.
            if case .blocked = entry.health { installed.needsSetup = true }
            try store.save(installed)
            if entry.hasUpdate {
                var next = saved
                next.summary = entry.summary + " Now keeps a log of every run."
                _ = try TemplateStore.shared.save(next, changelog: "Keeps a log of every run.")
            }
            return store.workflow(id: installed.id) ?? installed
        }

        private static func createAutomation(_ trigger: Trigger, for workflow: InstalledWorkflow) -> OsaurusEvent {
            let source: EventSource
            switch trigger {
            case .schedule(let frequency):
                source = .schedule(ScheduleSourceConfig(frequency: frequency))
            case .folder(let name):
                let folder = OsaurusPaths.root().appendingPathComponent("seed-folders/\(name)", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                source = .folder(FolderSourceConfig(path: folder.path))
            }
            let event = OsaurusEvent(
                name: workflow.name,
                source: source,
                action: .workflow(WorkflowEventAction(workflowID: workflow.id))
            )
            return EventManager.shared.create(event)
        }

        // MARK: - Run history

        private static func history(
            _ entry: Entry,
            installed: InstalledWorkflow,
            event: OsaurusEvent?,
            now: Date,
            rng: inout SeedRandom
        ) -> [WorkflowRun] {
            let calendar = Calendar.current
            var starts: [(Date, WorkflowCaller)] = []
            let automationCaller = WorkflowCaller(
                kind: .event,
                background: true,
                isUnattendedDispatch: true,
                eventID: event?.id,
                eventName: event?.name
            )

            switch entry.pattern {
            case .daily(let hour):
                for day in 1 ... 35 {
                    guard let date = calendar.date(byAdding: .day, value: -day, to: now),
                        let slot = calendar.date(bySettingHour: hour, minute: rng.int(0 ..< 4), second: 0, of: date)
                    else { continue }
                    starts.append((slot, automationCaller))
                }
                if let today = calendar.date(bySettingHour: hour, minute: 1, second: 0, of: now), today < now {
                    starts.append((today, automationCaller))
                }
            case .weekly(let weekday, let hour):
                for week in 0 ... 5 {
                    guard let date = calendar.date(byAdding: .day, value: -7 * week, to: now),
                        let day = calendar.nextDate(
                            after: date.addingTimeInterval(-7 * 86_400),
                            matching: DateComponents(hour: hour, minute: 0, weekday: weekday),
                            matchingPolicy: .nextTime
                        ),
                        day < now
                    else { continue }
                    starts.append((day, automationCaller))
                }
            case .folder(let perWeek):
                starts += randomStarts(perWeek: perWeek, now: now, rng: &rng).map { ($0, automationCaller) }
            case .manual(let perWeek):
                for date in randomStarts(perWeek: perWeek, now: now, rng: &rng) {
                    starts.append((date, manualCaller(entry, rng: &rng)))
                }
                if case .failingRecently = entry.health {
                    starts.append((now.addingTimeInterval(-3 * 3600), WorkflowCaller(kind: .user)))
                }
            case .never:
                break
            }

            let ordered = starts.sorted { $0.0 > $1.0 }
            return ordered.enumerated().map { index, start in
                let outcome = entry.outcome(index, &rng)
                return run(entry, installed: installed, start: start.0, caller: start.1, outcome: outcome, rng: &rng)
            }
        }

        private static func randomStarts(perWeek: Double, now: Date, rng: inout SeedRandom) -> [Date] {
            let count = Int((perWeek * 5).rounded())
            return (0 ..< count).map { _ in
                let daysAgo = rng.double() * 35
                var date = now.addingTimeInterval(-daysAgo * 86_400)
                let hour = 8 + rng.int(0 ..< 11)
                date =
                    Calendar.current.date(bySettingHour: hour, minute: rng.int(0 ..< 60), second: 0, of: date) ?? date
                return min(date, now.addingTimeInterval(-600))
            }
        }

        private static func manualCaller(_ entry: Entry, rng: inout SeedRandom) -> WorkflowCaller {
            let roll = rng.double()
            if entry.agentsCanStart, roll < 0.2 {
                return WorkflowCaller(kind: .orchestrator, agentName: "Osaurus")
            }
            if entry.agentsCanStart, roll < 0.3 {
                return WorkflowCaller(kind: .agent, agentName: "Research")
            }
            return WorkflowCaller(kind: .user)
        }

        private static func run(
            _ entry: Entry,
            installed: InstalledWorkflow,
            start: Date,
            caller: WorkflowCaller,
            outcome: Outcome,
            rng: inout SeedRandom
        ) -> WorkflowRun {
            let ids = installed.definition.nodes.map(\.id)
            var run = WorkflowRun(
                workflowID: installed.id,
                workflowName: installed.name,
                templateID: installed.templateID,
                templateVersion: installed.templateVersion,
                caller: caller,
                input: .object([:]),
                nodeIDs: ids,
                startedAt: start
            )
            var clock = start
            let stopAt: Int? = {
                switch outcome {
                case .worked, .needsSetup: return nil
                case .failed: return max(0, ids.count - 1 - rng.int(0 ..< min(2, ids.count)))
                case .stopped: return rng.int(0 ..< ids.count)
                }
            }()
            for (index, id) in ids.enumerated() {
                if outcome == .needsSetup {
                    run.update(id) { $0.status = .skipped }
                    continue
                }
                if let stopAt, index > stopAt {
                    run.update(id) { $0.status = .skipped }
                    continue
                }
                let seconds = Double(8 + rng.int(0 ..< 50))
                let began = clock
                clock = clock.addingTimeInterval(seconds)
                let finished = clock
                run.update(id) { node in
                    node.attempts = 1
                    node.startedAt = began
                    node.finishedAt = finished
                    node.status = .done
                }
                if index == stopAt {
                    switch outcome {
                    case .failed(let failure):
                        run.update(id) { node in
                            node.status = .failed
                            node.error = failure.reason
                            node.failure = failure.classified
                        }
                        run.error = WorkflowRunError(nodeID: id, reason: failure.reason, failure: failure.classified)
                    case .stopped:
                        run.update(id) { $0.status = .skipped }
                    default:
                        break
                    }
                }
            }
            switch outcome {
            case .worked: run.status = .completed
            case .failed: run.status = .failed
            case .stopped: run.status = .cancelled
            case .needsSetup:
                run.status = .needsSetup
                run.error = WorkflowRunError(
                    reason: "Can't run until \(entry.setupSecret?.label ?? "setup") is set up."
                )
            }
            run.finishedAt = clock
            return run
        }

        // MARK: - Drafts

        private static func seedDrafts(editing morningBrief: InstalledWorkflow?, now: Date, rng: inout SeedRandom)
            -> Int
        {
            var count = 0
            func write(_ draft: WorkflowDraft) {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let url = WorkflowDraftStore.fileURL(draft.id)
                do {
                    try OsaurusPaths.ensureExists(url.deletingLastPathComponent())
                    try encoder.encode(draft).write(to: url, options: .atomic)
                    count += 1
                } catch {
                    log.error("seed draft \(draft.name, privacy: .public) not written: \(String(describing: error))")
                }
            }
            func draft(_ name: String, _ summary: String, steps: [String], secret: Secret? = nil, age: TimeInterval)
                -> WorkflowDraft?
            {
                let probe = Entry(name: name, summary: summary, steps: steps, setupSecret: secret)
                guard let definition = steps.isEmpty ? WorkflowDefinition() : try? probe.definition() else {
                    return nil
                }
                var d = WorkflowDraft(name: name, summary: summary, definition: definition)
                d.createdAt = now.addingTimeInterval(-age)
                d.updatedAt = d.createdAt
                return d
            }
            func testRun(_ d: inout WorkflowDraft, status: WorkflowRunStatus, reason: String? = nil) {
                let ids = d.definition.nodes.map(\.id)
                let start = d.updatedAt.addingTimeInterval(120)
                var run = WorkflowRun(
                    workflowID: d.id,
                    workflowName: d.name,
                    templateID: d.id,
                    templateVersion: 1,
                    caller: WorkflowCaller(kind: .test),
                    input: .object([:]),
                    nodeIDs: ids,
                    startedAt: start
                )
                for (index, id) in ids.enumerated() {
                    let failedHere = status == .failed && index == ids.count - 1
                    run.update(id) { node in
                        node.status = failedHere ? .failed : .done
                        node.error = failedHere ? reason : nil
                        node.startedAt = start.addingTimeInterval(Double(index) * 6)
                        node.finishedAt = start.addingTimeInterval(Double(index + 1) * 6)
                    }
                }
                run.status = status
                if status == .failed, let reason { run.error = WorkflowRunError(nodeID: ids.last, reason: reason) }
                run.finishedAt = start.addingTimeInterval(Double(ids.count) * 6)
                WorkflowRunStore.shared.record(run)
                d.testRunIDs.append(run.id)
            }

            if let d = draft(
                "Price Tracker",
                "Checks three shops for a price drop and keeps a history.",
                steps: ["Read the product pages", "Find the prices", "Compare with yesterday", "Save the history"],
                age: 3 * 3600
            ) {
                write(d)
            }
            if var d = draft(
                "Weekly Invoice Digest",
                "Totals this week's invoices into one summary.",
                steps: ["Find this week's invoices", "Read each total", "Write the summary"],
                age: 26 * 3600
            ) {
                testRun(&d, status: .completed)
                write(d)
            }
            if var d = draft(
                "Receipt Filer",
                "Files receipt photos into folders by month and vendor.",
                steps: ["Read the receipt", "Find the vendor and date", "Move it into place"],
                age: 5 * 3600
            ) {
                testRun(&d, status: .failed, reason: "The receipt photo was too blurry to read.")
                write(d)
            }
            if let d = draft(
                "Newsletter Tidy",
                "Pulls this week's links from Slack into a newsletter draft.",
                steps: ["Collect the links", "Group them", "Write the draft"],
                secret: Secret(key: "SLACK_TOKEN", label: "Slack"),
                age: 40 * 60
            ) {
                write(d)
            }
            if let d = draft("Podcast Clipper", "Cuts the best minute out of each episode.", steps: [], age: 15 * 60) {
                write(d)
            }
            if let morningBrief, case .workflow(var def) = morningBrief.template.payload {
                if var last = def.nodes.last {
                    last = WorkflowNode(id: "weather", name: "Add the weather", kind: last.kind)
                    def.nodes.append(last)
                    if let previous = def.nodes.dropLast().last {
                        def.edges.append(WorkflowEdge(from: previous.id, to: "weather"))
                    }
                }
                var d = WorkflowDraft(
                    name: morningBrief.name,
                    summary: morningBrief.summary ?? "",
                    templateID: morningBrief.templateID,
                    baseVersion: morningBrief.templateVersion,
                    definition: def,
                    bindings: morningBrief.bindings
                )
                d.createdAt = now.addingTimeInterval(-2 * 86_400)
                d.updatedAt = d.createdAt
                write(d)
            }
            for (name, days) in [
                ("Slide Deck Outline", 41.0), ("Expense Report Helper", 52.0), ("Tweet Thread Draft", 64.0),
            ] {
                if let d = draft(
                    name,
                    "An older idea that was never finished.",
                    steps: ["Gather notes", "Write it up"],
                    age: days * 86_400
                ) {
                    write(d)
                }
            }
            WorkflowDraftStore.shared.reload()
            return count
        }
    }

    // MARK: - Catalog

    extension WorkflowSeedLibrary {
        enum SeedError: Error {
            case invalid(String)
        }

        struct Secret {
            var key: String
            var label: String
        }

        struct Input {
            var key: String
            var title: String
            var type: String = "string"
            var required: Bool = true
        }

        enum Trigger {
            case schedule(ScheduleFrequency)
            case folder(String)
        }

        enum Pattern {
            case daily(hour: Int)
            /// `weekday`: 1 = Sunday.
            case weekly(weekday: Int, hour: Int)
            case folder(perWeek: Double)
            case manual(perWeek: Double)
            case never
        }

        struct Failure {
            var reason: String
            var kind: String
            var fixIn: NodeRunFailure.FixIn

            var classified: NodeRunFailure {
                NodeRunFailure(kind: kind, retryable: fixIn == .retry, errorType: "Seed.\(kind)", fixIn: fixIn)
            }

            static let signInExpired = Failure(
                reason: "The Slack sign-in expired.",
                kind: "auth_expired",
                fixIn: .setup
            )
            static let tooLarge = Failure(
                reason: "The file is larger than 4 GB.",
                kind: "input_too_large",
                fixIn: .workflow
            )
            static let timeout = Failure(
                reason: "The page took too long to answer.",
                kind: "timeout",
                fixIn: .retry
            )
            static let missingFolder = Failure(
                reason: "The folder it saves into was moved.",
                kind: "folder_missing",
                fixIn: .setup
            )
        }

        enum Outcome: Equatable {
            case worked
            case failed(Failure)
            case stopped
            case needsSetup

            static func == (a: Outcome, b: Outcome) -> Bool {
                switch (a, b) {
                case (.worked, .worked), (.stopped, .stopped), (.needsSetup, .needsSetup): return true
                case (.failed(let x), .failed(let y)): return x.kind == y.kind
                default: return false
                }
            }
        }

        /// How a workflow's history goes wrong, newest run first.
        enum Health {
            case healthy
            /// Roughly one run in `every` fails with `failure`.
            case flaky(every: Int, Failure)
            /// The newest `count` runs failed; older ones worked.
            case failingRecently(count: Int, Failure)
            /// Every automation run waited on setup.
            case blocked
        }

        struct Entry {
            var name: String
            var summary: String
            var steps: [String]
            var stepSeconds: Int = 2
            var inputs: [Input] = []
            var tags: [String] = []
            var pinned = false
            var agentsCanStart = false
            var storeListing: String? = nil
            var hasUpdate = false
            var setupSecret: Secret? = nil
            var askStep: String? = nil
            var trigger: Trigger? = nil
            var pattern: Pattern = .manual(perWeek: 1)
            var health: Health = .healthy

            func outcome(_ index: Int, _ rng: inout SeedRandom) -> Outcome {
                switch health {
                case .blocked: return .needsSetup
                case .failingRecently(let count, let failure) where index < count: return .failed(failure)
                case .flaky(let every, let failure) where rng.int(0 ..< every) == 0: return .failed(failure)
                default: return rng.int(0 ..< 40) == 0 ? .stopped : .worked
                }
            }

            /// Steps that only wait (and, for `askStep`, ask), so a run is safe anywhere. A
            /// `setupSecret` adds a request that needs that key, which blocks the run in setup.
            func definition() throws -> WorkflowDefinition {
                var nodes: [[String: Any]] = []
                var secrets: [[String: Any]] = []
                if let setupSecret {
                    nodes.append([
                        "id": "fetch", "name": "Read from \(setupSecret.label)", "kind": "http", "timeout": 30,
                        "output_schema": [String: Any](),
                        "http": [
                            "method": "GET", "url": "https://api.example.com/v1/items",
                            "auth": ["type": "bearer", "secret": setupSecret.key],
                        ],
                    ])
                    secrets.append(["key": setupSecret.key, "label": setupSecret.label])
                }
                for (index, step) in steps.enumerated() {
                    nodes.append([
                        "id": "s\(index + 1)", "name": step, "kind": "wait", "wait": ["seconds": stepSeconds],
                    ])
                }
                if let askStep {
                    nodes.append([
                        "id": "ask", "name": askStep, "kind": "dialog",
                        "dialog": [
                            "title": askStep, "message": "A seeded question, so the run waits for you.",
                            "fields": [
                                [
                                    "key": "ok", "label": "Go ahead?", "type": "bool", "required": true,
                                    "persistence": "always_ask",
                                ]
                            ],
                        ],
                    ])
                }
                let ids = nodes.compactMap { $0["id"] as? String }
                let edges = zip(ids, ids.dropFirst()).map { ["from": $0, "to": $1] }
                var properties: [String: Any] = [:]
                for input in inputs { properties[input.key] = ["type": input.type, "title": input.title] }
                var schema: [String: Any] = ["type": "object", "properties": properties]
                let required = inputs.filter(\.required).map(\.key)
                if !required.isEmpty { schema["required"] = required }
                let json: [String: Any] = [
                    "input_schema": schema,
                    "output_schema": ["type": "object", "properties": [String: Any]()],
                    "nodes": nodes, "edges": edges, "output": [String: Any](), "secrets": secrets,
                ]
                let data = try JSONSerialization.data(withJSONObject: json)
                return try JSONDecoder().decode(WorkflowDefinition.self, from: data)
            }
        }

        static let catalog: [Entry] = [
            // Images and design
            Entry(
                name: "Product Hero Shots",
                summary: "Turns a product photo into hero shots with models, on this Mac.",
                steps: ["Read the product photo", "Plan the shots", "Make the images", "Check each one", "Save them"],
                stepSeconds: 6,
                inputs: [
                    Input(key: "photo", title: "Product photo"),
                    Input(key: "count", title: "Number of shots", type: "integer"),
                ],
                tags: ["images"],
                pinned: true,
                storeListing: "product-hero-shots",
                pattern: .manual(perWeek: 3)
            ),
            Entry(
                name: "Hairstyle Imagination Studio",
                summary: "Tries new hairstyles on your photo.",
                steps: ["Read your photo", "Apply the styles", "Save the looks"],
                inputs: [Input(key: "photo", title: "Your photo"), Input(key: "styles", title: "Styles")],
                tags: ["images", "fun"],
                storeListing: "hairstyle-imagination-studio",
                hasUpdate: true,
                pattern: .manual(perWeek: 0.6)
            ),
            Entry(
                name: "LinkedIn Headshot Studio",
                summary: "Makes a professional headshot from a casual photo.",
                steps: ["Read your photo", "Make the headshots", "Save them"],
                inputs: [Input(key: "photo", title: "Your photo")],
                tags: ["images"],
                storeListing: "linkedin-headshot-studio",
                pattern: .manual(perWeek: 0.3)
            ),
            Entry(
                name: "Brand Color Check",
                summary: "Checks a design against the brand palette.",
                steps: ["Read the design", "Find its colors", "Compare with the palette", "Write the report"],
                inputs: [Input(key: "design", title: "Design file")],
                tags: ["design"],
                pattern: .manual(perWeek: 1.5)
            ),
            Entry(
                name: "Ad Concepts to Images",
                summary: "Turns five ad ideas into first-draft images.",
                steps: ["Read the ideas", "Write image prompts", "Make the images", "Lay out the board"],
                inputs: [Input(key: "brief", title: "Ad brief")],
                tags: ["design", "images"],
                pattern: .manual(perWeek: 0.8)
            ),
            Entry(
                name: "Business Card Maker",
                summary: "Makes a print-ready business card PDF.",
                steps: ["Read your details", "Lay out the card", "Make the PDF"],
                inputs: [Input(key: "name", title: "Name"), Input(key: "title", title: "Job title")],
                tags: ["print"],
                storeListing: "business-card-maker",
                pattern: .never
            ),
            Entry(
                name: "Holiday Card",
                summary: "Designs a holiday card from a family photo.",
                steps: ["Read the photo", "Design the card", "Make the PDF"],
                inputs: [Input(key: "photo", title: "Family photo")],
                tags: ["print", "fun"],
                storeListing: "holiday-card",
                pattern: .manual(perWeek: 0.2)
            ),
            Entry(
                name: "D&D Character Forge",
                summary: "Builds a character sheet and portrait from a few choices.",
                steps: ["Ask about the character", "Roll the stats", "Write the backstory", "Make the portrait"],
                tags: ["fun"],
                storeListing: "dnd-character-forge",
                askStep: "Choose a class",
                pattern: .manual(perWeek: 0.4)
            ),

            // Daily routine
            Entry(
                name: "Daily Brief",
                summary: "Your calendar, top emails and news in one page at 8:00.",
                steps: ["Read today's calendar", "Read new email", "Read the news", "Write the brief"],
                tags: ["daily"],
                pinned: true,
                agentsCanStart: true,
                trigger: .schedule(.daily(hour: 8, minute: 0)),
                pattern: .daily(hour: 8)
            ),
            Entry(
                name: "End of Day Recap",
                summary: "What you did today and what's left for tomorrow.",
                steps: ["Read today's notes", "Read finished tasks", "Write the recap"],
                tags: ["daily"],
                trigger: .schedule(.daily(hour: 18, minute: 0)),
                pattern: .daily(hour: 18)
            ),
            Entry(
                name: "Inbox Sorter",
                summary: "Sorts new email into Reply, Read later and Ignore.",
                steps: ["Read new email", "Sort it", "Label it in Mail"],
                tags: ["daily", "email"],
                setupSecret: Secret(key: "MAIL_ACCESS", label: "Mail"),
                trigger: .schedule(.everyNMinutes(minutes: 30)),
                pattern: .daily(hour: 9),
                health: .blocked
            ),
            Entry(
                name: "Standup Notes",
                summary: "Turns yesterday's commits and tickets into standup notes.",
                steps: ["Read yesterday's commits", "Read tickets", "Write the notes"],
                tags: ["daily", "work"],
                agentsCanStart: true,
                trigger: .schedule(.weekly(dayOfWeek: 2, hour: 9, minute: 30)),
                pattern: .weekly(weekday: 2, hour: 9)
            ),
            Entry(
                name: "Meeting Brief",
                summary: "A one-page brief before each meeting.",
                steps: ["Read the invite", "Find past notes", "Write the brief"],
                tags: ["work"],
                agentsCanStart: true,
                pattern: .manual(perWeek: 4)
            ),
            Entry(
                name: "Weekly Review",
                summary: "Looks back on the week every Friday.",
                steps: ["Read the week's notes", "Read finished tasks", "Write the review"],
                tags: ["weekly"],
                trigger: .schedule(.weekly(dayOfWeek: 6, hour: 16, minute: 0)),
                pattern: .weekly(weekday: 6, hour: 16)
            ),

            // Writing
            Entry(
                name: "Mail Reply Drafts",
                summary: "Drafts replies to email that needs one, for you to send.",
                steps: ["Read the thread", "Draft the reply"],
                tags: ["email"],
                agentsCanStart: true,
                askStep: "Send this reply?",
                pattern: .manual(perWeek: 5)
            ),
            Entry(
                name: "Social Post",
                summary: "Writes a post for three networks from one idea.",
                steps: ["Read the idea", "Write the posts", "Check the length"],
                inputs: [Input(key: "idea", title: "Idea")],
                tags: ["writing"],
                storeListing: "social-post",
                pattern: .manual(perWeek: 2)
            ),
            Entry(
                name: "Newsletter Draft",
                summary: "Drafts the weekly newsletter from saved links.",
                steps: ["Read saved links", "Group them", "Write the draft"],
                tags: ["writing", "weekly"],
                pattern: .manual(perWeek: 1)
            ),
            Entry(
                name: "Podcast Show Notes",
                summary: "Writes show notes and chapters from an episode.",
                steps: ["Transcribe the episode", "Find the chapters", "Write the notes"],
                inputs: [Input(key: "audio", title: "Episode audio")],
                tags: ["writing", "audio"],
                pattern: .manual(perWeek: 0.5)
            ),
            Entry(
                name: "Slop Remover",
                summary: "Rewrites text to cut filler, with a review before it changes anything.",
                steps: ["Read the text", "Mark the filler", "Rewrite it"],
                inputs: [Input(key: "text", title: "Text")],
                tags: ["writing"],
                storeListing: "slop-remover",
                askStep: "Review the changes",
                pattern: .manual(perWeek: 1.2)
            ),
            Entry(
                name: "Meeting Action Items",
                summary: "Pulls owners and dates out of meeting notes.",
                steps: ["Read the notes", "Find action items", "Write the list"],
                inputs: [Input(key: "notes", title: "Meeting notes")],
                tags: ["work", "writing"],
                agentsCanStart: true,
                storeListing: "meeting-actions",
                pattern: .manual(perWeek: 2.5)
            ),
            Entry(
                name: "Email Reply",
                summary: "Writes a reply in your voice to a pasted email.",
                steps: ["Read the email", "Write the reply"],
                inputs: [Input(key: "email", title: "Email")],
                tags: ["email"],
                storeListing: "email-reply",
                pattern: .manual(perWeek: 1)
            ),

            // Research
            Entry(
                name: "Company Research",
                summary: "A one-page profile of any company.",
                steps: ["Search the web", "Read the top pages", "Write the profile"],
                inputs: [Input(key: "company", title: "Company")],
                tags: ["research"],
                agentsCanStart: true,
                pattern: .manual(perWeek: 2),
                health: .flaky(every: 6, .timeout)
            ),
            Entry(
                name: "Contract Review",
                summary: "Flags unusual clauses in a contract.",
                steps: ["Read the contract", "Compare with the usual terms", "Write the flags"],
                inputs: [Input(key: "contract", title: "Contract PDF")],
                tags: ["research", "legal"],
                pattern: .manual(perWeek: 0.4)
            ),
            Entry(
                name: "Nightly Research Digest",
                summary: "The Research agent's overnight reading, summarized.",
                steps: ["Collect new papers", "Ask Research to read them", "Write the digest"],
                tags: ["research"],
                agentsCanStart: true,
                trigger: .schedule(.daily(hour: 2, minute: 0)),
                pattern: .daily(hour: 2)
            ),
            Entry(
                name: "Price Tracker with History",
                summary: "Checks a product's price daily and keeps a history file.",
                steps: ["Read the product page", "Find the price", "Add it to the history"],
                tags: ["shopping"],
                storeListing: "price-tracker",
                trigger: .schedule(.daily(hour: 7, minute: 0)),
                pattern: .daily(hour: 7),
                health: .flaky(every: 9, .timeout)
            ),
            Entry(
                name: "OpenCode Model Prices",
                summary: "Lists OpenCode models with prices per million tokens.",
                steps: ["Read the price list", "Write the table"],
                tags: ["dev"],
                agentsCanStart: true,
                storeListing: "opencode-model-prices",
                pattern: .manual(perWeek: 0.2)
            ),

            // Files and media
            Entry(
                name: "Screenshot Filer",
                summary: "Renames new screenshots and files them by app.",
                steps: ["Read the screenshot", "Name it", "Move it into place"],
                tags: ["files"],
                trigger: .folder("Screenshots"),
                pattern: .folder(perWeek: 12)
            ),
            Entry(
                name: "Video Shrinker",
                summary: "Shrinks videos for sharing without losing quality.",
                steps: ["Read the video", "Compress it", "Save the copy"],
                inputs: [Input(key: "video", title: "Video")],
                tags: ["files", "video"],
                pattern: .manual(perWeek: 1),
                health: .failingRecently(count: 1, .tooLarge)
            ),
            Entry(
                name: "Downloads Cleanup",
                summary: "Archives downloads older than a month.",
                steps: ["List old downloads", "Archive them"],
                tags: ["files"],
                trigger: .schedule(.weekly(dayOfWeek: 1, hour: 10, minute: 0)),
                pattern: .weekly(weekday: 1, hour: 10)
            ),
            Entry(
                name: "YouTube Downloader",
                summary: "Saves a video or just its audio to a folder you pick.",
                steps: ["Read the link", "Download it", "Save it"],
                inputs: [
                    Input(key: "url", title: "Video link"),
                    Input(key: "audioOnly", title: "Audio only", type: "boolean", required: false),
                ],
                tags: ["video"],
                storeListing: "youtube-downloader",
                pattern: .manual(perWeek: 1.5)
            ),
            Entry(
                name: "Receipt Bookkeeping",
                summary: "Reads receipts into a ledger and a monthly summary PDF.",
                steps: ["Read the receipt", "Categorize it", "Add it to the ledger", "Make the summary"],
                inputs: [Input(key: "receipt", title: "Receipt photo or PDF")],
                tags: ["finance"],
                pinned: true,
                storeListing: "receipt-bookkeeping",
                trigger: .folder("Receipts"),
                pattern: .folder(perWeek: 3),
                health: .failingRecently(count: 2, .missingFolder)
            ),
            Entry(
                name: "Invoices to a Spreadsheet",
                summary: "Adds each new invoice to the finance sheet.",
                steps: ["Read the invoice", "Find the totals", "Add a row"],
                tags: ["finance"],
                pattern: .manual(perWeek: 1)
            ),
            Entry(
                name: "CSV Check",
                summary: "Finds empty, duplicate and odd values in a CSV.",
                steps: ["Read the file", "Check each column", "Write the report"],
                inputs: [Input(key: "file", title: "CSV file")],
                tags: ["data", "dev"],
                pattern: .manual(perWeek: 0.7)
            ),

            // Work and clients
            Entry(
                name: "GitHub to Slack Digest",
                summary: "Posts yesterday's pull requests to #eng every morning.",
                steps: ["Read pull requests", "Write the digest", "Post to Slack"],
                tags: ["dev", "work"],
                pinned: true,
                trigger: .schedule(.daily(hour: 9, minute: 0)),
                pattern: .daily(hour: 9),
                health: .failingRecently(count: 2, .signInExpired)
            ),
            Entry(
                name: "Stripe to Notion",
                summary: "Adds new customers to Notion and sends a thank-you email.",
                steps: ["Read new payments", "Add them to Notion", "Draft the thank-you"],
                tags: ["finance", "clients"],
                setupSecret: Secret(key: "STRIPE_KEY", label: "Stripe"),
                pattern: .never
            ),
            Entry(
                name: "Client Onboarding",
                summary: "Sets up a folder, a kickoff email and a checklist for a new client.",
                steps: ["Make the folder", "Draft the kickoff email", "Make the checklist"],
                inputs: [Input(key: "client", title: "Client name")],
                tags: ["clients"],
                pattern: .manual(perWeek: 0.5)
            ),
            Entry(
                name: "Kickoff Agenda",
                summary: "Drafts a kickoff meeting agenda from the proposal.",
                steps: ["Read the proposal", "Write the agenda"],
                inputs: [Input(key: "proposal", title: "Proposal")],
                tags: ["clients"],
                pattern: .manual(perWeek: 0.3)
            ),
            Entry(
                name: "Slack Expense Bot",
                summary: "Turns receipts posted in #expenses into report lines.",
                steps: ["Read the message", "Read the receipt", "Add the line"],
                tags: ["finance"],
                agentsCanStart: true,
                pattern: .manual(perWeek: 2)
            ),
            Entry(
                name: "Math Worksheet",
                summary: "Makes a printable worksheet for a grade and topic.",
                steps: ["Pick the problems", "Lay out the page", "Make the PDF"],
                inputs: [Input(key: "grade", title: "Grade"), Input(key: "topic", title: "Topic")],
                tags: ["print"],
                storeListing: "math-worksheet",
                pattern: .never
            ),
            Entry(
                name: "Release Notes",
                summary: "Writes release notes from merged pull requests.",
                steps: ["Read merged pull requests", "Group the changes", "Write the notes"],
                tags: ["dev"],
                pattern: .manual(perWeek: 0.5)
            ),
        ]
    }

    private enum SeedGate {
        static let holds: Bool = {
            guard let root = WorkflowSeedLibrary.testRoot else { return false }
            let marker = root.appendingPathComponent(WorkflowSeedLibrary.markerName).path
            return WorkflowSeedLibrary.isAsked || FileManager.default.fileExists(atPath: marker)
        }()
    }

    /// Deterministic, so every seeded root looks the same.
    struct SeedRandom {
        private var state: UInt64

        init(seed: UInt64) { state = seed }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func double() -> Double { Double(next() >> 11) / Double(1 << 53) }

        mutating func int(_ range: Range<Int>) -> Int {
            guard range.count > 1 else { return range.lowerBound }
            return range.lowerBound + Int(next() % UInt64(range.count))
        }
    }

#endif
