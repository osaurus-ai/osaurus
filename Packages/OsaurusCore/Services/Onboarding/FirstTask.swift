//
//  FirstTask.swift
//  osaurus
//
//  The first things a newcomer can try from Home's Start card. Each task
//  is one default workflow and the agent that does it: what it reads, what
//  it never does, the access macOS asks for, and two things to try next
//  from the same agent. The card says all of it before anything runs.
//

import AppKit
import Foundation

enum FirstTask: String, CaseIterable, Identifiable, Sendable {
    case seeMyDay = "see_my_day"
    case catchUpOnEmail = "catch_up_on_email"
    case lookSomethingUp = "look_something_up"
    case tidyDownloads = "tidy_downloads"
    case catchUpOnProject = "catch_up_on_project"

    var id: String { rawValue }

    /// The default workflows the tasks run, by template id.
    enum Template {
        static let morningBrief = id(201)
        static let meetingPrep = id(202)
        static let mailTriage = id(203)
        static let newDownload = id(204)
        static let endOfDay = id(205)
        static let researchBrief = id(206)
        static let repoDigest = id(207)

        private static func id(_ suffix: Int) -> UUID {
            UUID(uuidString: String(format: "0f5c1a4e-6b7d-4c1a-9a01-%012d", suffix))!
        }
    }

    /// What has to happen before the task can run.
    enum Access: Equatable, Sendable {
        /// macOS permissions. A denied `required` one ends in the refusal;
        /// an `optional` one only leaves part of the result out.
        case permissions(required: [SystemPermission], optional: [SystemPermission])
        /// Keeper reads Downloads; the first read raises the macOS dialog.
        case downloadsFolder
        /// Builder reads a project the person picks.
        case projectFolder
        /// Scout looks up a topic the person types.
        case topic
    }

    /// A next thing to try from the same agent.
    struct Next: Equatable, Sendable, Identifiable {
        /// Already localized.
        let title: String
        let templateID: UUID
        var id: UUID { templateID }
    }

    /// The three offered first, then the ones under More ideas.
    static let primary: [FirstTask] = [.seeMyDay, .catchUpOnEmail, .lookSomethingUp]
    static let more: [FirstTask] = [.tidyDownloads, .catchUpOnProject]

    var teammate: Teammate {
        switch self {
        case .seeMyDay: return .planner
        case .catchUpOnEmail: return .courier
        case .lookSomethingUp: return .scout
        case .tidyDownloads: return .keeper
        case .catchUpOnProject: return .builder
        }
    }

    var templateID: UUID {
        switch self {
        case .seeMyDay: return Template.morningBrief
        case .catchUpOnEmail: return Template.mailTriage
        case .lookSomethingUp: return Template.researchBrief
        case .tidyDownloads: return Template.newDownload
        case .catchUpOnProject: return Template.repoDigest
        }
    }

    var access: Access {
        switch self {
        case .seeMyDay: return .permissions(required: [.calendar, .reminders], optional: [.automationMail])
        case .catchUpOnEmail: return .permissions(required: [.automationMail], optional: [])
        case .lookSomethingUp: return .topic
        case .tidyDownloads: return .downloadsFolder
        case .catchUpOnProject: return .projectFolder
        }
    }

    /// Mail, calendar, files or code: these wait for a private model that
    /// is still downloading, and say where the data goes on a provider.
    var readsPersonalData: Bool { access != .topic }

    var symbol: String { teammate.symbol }

    var title: String {
        switch self {
        case .seeMyDay: return L("See my day")
        case .catchUpOnEmail: return L("Catch up on email")
        case .lookSomethingUp: return L("Look something up")
        case .tidyDownloads: return L("Sort my downloads")
        case .catchUpOnProject: return L("Catch up on a project")
        }
    }

    /// What you get, in one line under the title.
    var detail: String {
        switch self {
        case .seeMyDay: return L("Today's events, what's due, and anything that needs a reply.")
        case .catchUpOnEmail: return L("What needs a reply, sorted from the rest.")
        case .lookSomethingUp: return L("A short note on any topic, with a source for every claim.")
        case .tidyDownloads: return L("A name and a place for each new file in Downloads.")
        case .catchUpOnProject: return L("What changed this week and what is not saved to git yet.")
        }
    }

    /// The chip beside the title: what the task uses.
    var uses: String {
        switch self {
        case .seeMyDay: return L("Uses Calendar, Reminders and Mail")
        case .catchUpOnEmail: return L("Uses Mail")
        case .lookSomethingUp: return L("Searches the web")
        case .tidyDownloads: return L("Uses Downloads")
        case .catchUpOnProject: return L("Uses a project folder")
        }
    }

    /// What the agent reads, said before macOS asks. `agent` is the agent's
    /// name as the person knows it.
    func reads(agent: String) -> String {
        switch self {
        case .seeMyDay: return L("\(agent) reads today's events, what's due, and your unread mail.")
        case .catchUpOnEmail: return L("\(agent) reads your unread mail from the last three days.")
        case .lookSomethingUp: return L("\(agent) searches the web and writes a note with a source for every claim.")
        case .tidyDownloads: return L("\(agent) reads the newest files in your Downloads folder.")
        case .catchUpOnProject: return L("\(agent) reads the project folder you pick.")
        }
    }

    /// What the agent never does, from what the agents promise.
    var never: String {
        switch self {
        case .seeMyDay: return L("It never changes or sends anything.")
        case .catchUpOnEmail: return L("It never sends, moves or deletes a message.")
        case .lookSomethingUp: return L("It never reads your files. Its searches leave this Mac.")
        case .tidyDownloads: return L("It never moves, renames or deletes a file.")
        case .catchUpOnProject: return L("It never changes a file.")
        }
    }

    /// The access step's button. `granted` is true when there is nothing
    /// left for macOS to ask.
    func startButton(granted: Bool) -> String {
        switch self {
        case .seeMyDay: return granted ? L("Show My Day") : L("Allow and Show My Day")
        case .catchUpOnEmail: return granted ? L("Catch Up") : L("Allow and Catch Up")
        case .lookSomethingUp: return L("Look It Up")
        case .tidyDownloads: return L("Allow and Look at Downloads")
        case .catchUpOnProject: return L("Choose a Project")
        }
    }

    /// The calm line when macOS does not allow it. Nil for a task with no
    /// permission to refuse.
    var refusal: String? {
        switch self {
        case .seeMyDay: return L("No problem. Osaurus won't read your calendar. You can allow it later in System Settings.")
        case .catchUpOnEmail: return L("No problem. Osaurus won't read your mail. You can allow it later in System Settings.")
        case .tidyDownloads:
            return L("No problem. Osaurus won't read your Downloads folder. You can allow it later in System Settings.")
        case .lookSomethingUp, .catchUpOnProject: return nil
        }
    }

    /// The agent's introduction under the first result.
    func reveal(agent: String) -> String {
        switch self {
        case .seeMyDay:
            return L("\(agent) did this. It looks after your calendar and reminders, and Osaurus hands it jobs like this one.")
        case .catchUpOnEmail:
            return L("\(agent) did this. It looks after your email, and Osaurus hands it jobs like this one.")
        case .lookSomethingUp:
            return L("\(agent) did this. It looks things up on the web, and Osaurus hands it jobs like this one.")
        case .tidyDownloads:
            return L("\(agent) did this. It looks after your files and notes, and Osaurus hands it jobs like this one.")
        case .catchUpOnProject:
            return L("\(agent) did this. It works on code in a project folder, and Osaurus hands it jobs like this one.")
        }
    }

    /// Two more of the same agent's default workflows, where it has them.
    var tryNext: [Next] {
        switch self {
        case .seeMyDay:
            return [
                Next(title: L("Prep for my next meeting"), templateID: Template.meetingPrep),
                Next(title: L("Wrap up my day"), templateID: Template.endOfDay),
            ]
        case .catchUpOnEmail, .lookSomethingUp, .tidyDownloads, .catchUpOnProject:
            return []
        }
    }

    /// Topics a beginner can pick instead of typing one.
    static var topicExamples: [String] { [L("how heat pumps work"), L("the history of the Mac")] }

    /// The tasks this install can offer: the agent and its workflow are
    /// both here, so a task an organization's bundle left out never shows.
    @MainActor
    static func available(
        agents: [Agent] = AgentManager.shared.agents,
        workflow: (UUID) -> InstalledWorkflow? = { InstalledWorkflowStore.shared.workflow(templateID: $0) }
    ) -> [FirstTask] {
        let present = Set(agents.compactMap(\.teammate))
        return allCases.filter { present.contains($0.teammate) && workflow($0.templateID) != nil }
    }

    /// The task whose workflow came from `templateID`, for a Try next run.
    static func task(forTemplate templateID: UUID) -> FirstTask? {
        allCases.first { $0.templateID == templateID }
    }
}

// MARK: - Readiness

/// Whether a task can run now, read from its workflow's setup report so
/// "no model" and "waits for the download" have one source of truth.
enum FirstTaskReadiness: Equatable, Sendable {
    case ready
    /// No model to write the answer with.
    case noModel
    /// The private model is still downloading and this task waits for it.
    case waitsForDownload
    /// Something else is not set up; the title of the first thing.
    case needsSetup(String)

    /// `downloading`: the default model is a local one still downloading.
    /// Items the access step itself resolves (permissions and folders) do
    /// not count.
    static func make(_ report: SetupReport, access: FirstTask.Access, downloading: Bool) -> FirstTaskReadiness {
        let blocking = report.blocking.filter { !resolvedByAccess($0, access) }
        if blocking.contains(where: \.hasNoModel) { return .noModel }
        if downloading, blocking.contains(where: { $0.kind == .model }) { return .waitsForDownload }
        if let first = blocking.first { return .needsSetup(first.title) }
        return .ready
    }

    private static func resolvedByAccess(_ item: SetupItem, _ access: FirstTask.Access) -> Bool {
        switch item.kind {
        case .systemPermission:
            return true
        case .workingFolder, .folder:
            return access == .downloadsFolder || access == .projectFolder
        default:
            return false
        }
    }
}

// MARK: - Access

/// Asks macOS for what a task reads. Shared by Home's Start card and the
/// chat walkthrough; every system call is a seam for tests.
@MainActor
struct FirstTaskAccess {
    var requestPermission: (SystemPermission) async -> Bool = {
        await SystemPermissionService.shared.requestPermissionAndWait($0)
    }
    var isPermissionGranted: (SystemPermission) -> Bool = { SystemPermissionService.shared.isGranted($0) }
    /// `@MainActor` in the type, not just the default: a nonisolated async
    /// closure runs on the global executor, and its synchronous TeamSeeder
    /// call then trips the main-actor isolation check.
    var readDownloads: @MainActor () async -> Bool = { await FirstTaskAccess.readDownloadsFolder() }
    var pickProjectFolder: @MainActor () async -> URL? = { await FirstTaskAccess.runProjectPanel() }
    var setBuilderFolder: @MainActor (URL) -> Bool = { FirstTaskAccess.setBuilderFolder($0) }

    static let live = FirstTaskAccess()

    /// Nothing is left for macOS to ask. Folders are only known by reading.
    func isGranted(_ access: FirstTask.Access) -> Bool {
        switch access {
        case .permissions(let required, let optional): return (required + optional).allSatisfy(isPermissionGranted)
        case .topic: return true
        case .downloadsFolder, .projectFolder: return false
        }
    }

    /// Asks for each permission in turn, so one access step raises every
    /// dialog the run would. True when every required one was allowed. A
    /// project panel that was cancelled is false too.
    func request(_ access: FirstTask.Access) async -> Bool {
        switch access {
        case .permissions(let required, let optional):
            var allowed = true
            for permission in required where !isPermissionGranted(permission) {
                if !(await requestPermission(permission)) { allowed = false }
            }
            guard allowed else { return false }
            for permission in optional where !isPermissionGranted(permission) {
                _ = await requestPermission(permission)
            }
            return true
        case .downloadsFolder:
            return await readDownloads()
        case .projectFolder:
            guard let url = await pickProjectFolder() else { return false }
            return setBuilderFolder(url)
        case .topic:
            return true
        }
    }

    /// Asked with a permission, so a later read on the same subject does
    /// not raise a second dialog: Planner's asks read Reminders too.
    static func companionPermissions(_ permission: SystemPermission) -> [SystemPermission] {
        permission == .calendar ? [.reminders] : []
    }

    static func readDownloadsFolder() async -> Bool {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let readable = await Task.detached {
            (try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) != nil
        }.value
        if readable { await TeamSeeder.bookmarkWaitingFolders(at: downloads) }
        return readable
    }

    static func runProjectPanel() async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("Choose")
        panel.message = L("Choose the project Builder works in.")
        return await panel.beginModal() == .OK ? panel.url : nil
    }

    /// Gives Builder `url` as its working folder; false with no Builder.
    static func setBuilderFolder(_ url: URL) -> Bool {
        guard
            let builder = AgentManager.shared.agents.first(where: { $0.sourceTemplateID == Teammate.builder.templateID })
        else { return false }
        let bookmark = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        AgentManager.shared.updateWorkingFolder(for: builder.id, bookmark: bookmark, path: url.path)
        return true
    }
}
