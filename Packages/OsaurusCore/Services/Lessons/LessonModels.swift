//
//  LessonModels.swift
//  osaurus
//
//  The shape of the bundled lesson files (Resources/Lessons): the index
//  with Home's Start here quests and the lesson groups, one file per
//  lesson, and the scripted interview. Everything a lesson can point at or
//  do is a closed enum, so a typo in a file fails the catalog tests
//  instead of shipping a step that silently does nothing.
//

import Foundation

// MARK: - Index

struct LessonIndex: Codable, Equatable, Sendable {
    var version: Int
    var startHere: [LessonQuest]
    var groups: [LessonGroup]
    var milestones: [LessonMilestone]
    /// Lessons every learning plan starts with, in order: what the rest
    /// need working first.
    var essentials: [String]

    init(
        version: Int, startHere: [LessonQuest], groups: [LessonGroup], milestones: [LessonMilestone] = [],
        essentials: [String] = []
    ) {
        self.version = version
        self.startHere = startHere
        self.groups = groups
        self.milestones = milestones
        self.essentials = essentials
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        startHere = try c.decode([LessonQuest].self, forKey: .startHere)
        groups = try c.decode([LessonGroup].self, forKey: .groups)
        milestones = try c.decodeIfPresent([LessonMilestone].self, forKey: .milestones) ?? []
        essentials = try c.decodeIfPresent([String].self, forKey: .essentials) ?? []
    }
}

/// Something the person has done in the app, shown under What You've Done
/// from the first time `when` holds, whether or not a lesson taught it.
struct LessonMilestone: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var icon: String
    var when: LessonCondition
}

/// One of Home's Start here rows: the interview, or a lesson that turns
/// into a shortcut once the person already has what it teaches.
struct LessonQuest: Codable, Equatable, Identifiable, Sendable {
    enum Opens: Equatable, Sendable {
        case interview
        case lesson(String)
    }

    /// What a quest becomes for someone who already has the thing, like
    /// Go to Your Agents.
    struct Existing: Codable, Equatable, Sendable {
        var when: LessonCondition
        var title: String
        var detail: String
        var go: LessonDestination
    }

    var id: String
    var title: String
    var detail: String
    var icon: String
    var opens: Opens
    var existing: Existing?

    private enum CodingKeys: String, CodingKey { case id, title, detail, icon, interview, lesson, existing }

    init(id: String, title: String, detail: String, icon: String, opens: Opens, existing: Existing? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.icon = icon
        self.opens = opens
        self.existing = existing
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        detail = try c.decode(String.self, forKey: .detail)
        icon = try c.decode(String.self, forKey: .icon)
        existing = try c.decodeIfPresent(Existing.self, forKey: .existing)
        if let lesson = try c.decodeIfPresent(String.self, forKey: .lesson) {
            opens = .lesson(lesson)
        } else if try c.decodeIfPresent(Bool.self, forKey: .interview) == true {
            opens = .interview
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .lesson, in: c, debugDescription: "quest `\(id)` opens neither a lesson nor the interview")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(detail, forKey: .detail)
        try c.encode(icon, forKey: .icon)
        try c.encodeIfPresent(existing, forKey: .existing)
        switch opens {
        case .interview: try c.encode(true, forKey: .interview)
        case .lesson(let id): try c.encode(id, forKey: .lesson)
        }
    }
}

struct LessonGroup: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var lessons: [String]
}

// MARK: - Lesson

struct Lesson: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var summary: String
    var icon: String
    var minutes: Int
    /// What the person can do now, the headline when they finish.
    var accomplishment: String?
    var steps: [LessonStep]
}

struct LessonStep: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var body: String
    /// Where the step takes the person when it begins.
    var go: LessonDestination?
    /// The anchor glowing while the step is current.
    var highlight: String?
    /// What Show Me opens so the highlight can be seen.
    var reveal: LessonReveal?
    var actions: [LessonAction]?
    var notes: [LessonNote]?
    var control: LessonControl?
    /// Finishes the step on its own once true; without it the person
    /// presses the step's button.
    var completeWhen: LessonCondition?
    /// The manual step's button title. Defaults to Next or Finish.
    var button: String?
    /// A page on the web for people who want the longer story.
    var learnMore: LessonLink?
}

/// Something Show Me opens, never the step on its own.
enum LessonReveal: String, Codable, Sendable {
    /// The model picker in the message box.
    case modelPicker
}

/// A link a step offers at its foot. Opens in the browser, https only.
struct LessonLink: Codable, Equatable, Sendable {
    var title: String
    var url: URL
}

/// A line the step shows only while `when` holds, like a warning that the
/// selected model is small for workflows. `offer` adds a button that
/// switches the model, and only switches when pressed.
struct LessonNote: Codable, Equatable, Sendable {
    enum Tone: String, Codable, Sendable { case info, warning }

    var when: LessonCondition
    var tone: Tone
    var text: String
    var offer: LessonModelChoice?
}

/// Lesson copy marks on-screen labels as `**bold**`.
enum LessonText {
    static func attributed(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    /// The text as it reads on screen.
    static func plain(_ text: String) -> String { String(attributed(text).characters) }

    /// The labels set in bold.
    static func labels(in text: String) -> [String] {
        let attributed = attributed(text)
        return attributed.runs.compactMap { run in
            run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
                ? String(attributed[run.range].characters) : nil
        }
    }
}

// MARK: - Closed vocabularies

/// The places a step can take the person.
enum LessonDestination: String, Codable, CaseIterable, Sendable {
    case home
    case spaces
    case customizeHome
    case chat
    case newChat
    case newAgent
    case workflows
    case newWorkflow
    case agents
    case models
    case tools
    case permissions
    case automations
    case privacy
}

/// The text fields a lesson can read and fill.
enum LessonField: String, Codable, CaseIterable, Sendable {
    /// The open chat's composer.
    case chatInput
    /// The New Workflow page's composer.
    case workflowBrief
    /// The New Agent page's composer.
    case agentBrief
}

/// What a step does when it begins. Filling a field never sends it and
/// never replaces text the person typed.
enum LessonAction: Codable, Equatable, Sendable {
    case setText(LessonField, String)

    private enum CodingKeys: String, CodingKey { case setText }
    private struct SetText: Codable { var field: LessonField; var text: String }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let payload = try c.decode(SetText.self, forKey: .setText)
        self = .setText(payload.field, payload.text)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .setText(let field, let text): try c.encode(SetText(field: field, text: text), forKey: .setText)
        }
    }
}

/// A real control a step shows inline, so the person meets macOS's
/// permission prompt with a warning first.
enum LessonControl: Codable, Equatable, Sendable {
    case permission(SystemPermission)

    private enum CodingKeys: String, CodingKey { case permission }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self = .permission(try c.decode(SystemPermission.self, forKey: .permission))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .permission(let permission): try c.encode(permission, forKey: .permission)
        }
    }
}

/// A model a note can offer to switch to.
enum LessonModelChoice: String, Codable, CaseIterable, Sendable {
    /// The largest chat model downloaded on this Mac.
    case largestLocal
    /// The Osaurus Cloud model first run picks.
    case osaurusCloud
    /// The default end-to-end encrypted Osaurus Cloud model; none while
    /// encryption is off or no encrypted model is in the catalog.
    case encryptedCloud
    /// The largest chat model on this Mac with Effort levels, else the
    /// Osaurus Cloud model when it has them.
    case effortModel
}

/// What a condition can say about the model selected where the person is.
enum LessonModelKind: String, Codable, CaseIterable, Sendable {
    case none
    case local
    /// A local model under four billion parameters.
    case smallLocal
    case remote
    case osaurusCloud
    /// An Osaurus Cloud model whose turns go end-to-end encrypted.
    case encrypted
    case foundation
    /// A model whose catalog says it can't call tools.
    case noTools
    /// A model with Effort levels to choose from.
    case effortLevels
    /// A model that only turns thinking on or off.
    case thinkingOnly
    /// A model that can't change how hard it thinks. Not claimed while a
    /// local model's bundle is still being read.
    case noEffort
    /// Effort is set to Light (some models say Low).
    case lightEffort
    /// Effort is set to High or higher.
    case highEffort
    /// Effort is set to None, or thinking is off.
    case effortNone
}

/// Things a condition can count.
enum LessonCount: String, Codable, CaseIterable, Sendable {
    case chats
    /// Agents the person made, not the built-in ones or the team.
    case customAgents
    /// The person's agents plus New Agent drafts with something in them.
    case agents
    /// The person's installed workflows plus drafts in progress; the
    /// defaults first run installs don't count.
    case workflows
    case installedWorkflows
    case spaces
    case homeWidgets
    case spaceWidgets
    case automations
    case toolServers
    case workingFolders
    case calendarAgents
    case mailAgents
    case localModels
}

/// Where the person is in the main window.
enum LessonSurface: String, Codable, CaseIterable, Sendable {
    case home, chat, workflows, insights, help, newAgent, settings
}

// MARK: - Interview

struct LessonInterview: Codable, Equatable, Sendable {
    var questions: [LessonQuestion]
}

struct LessonQuestion: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var detail: String?
    var multiple: Bool
    var options: [LessonOption]
}

struct LessonOption: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    /// Lesson id to how strongly this answer recommends it.
    var weights: [String: Int]
}
