//
//  LessonCondition.swift
//  osaurus
//
//  What a lesson can read about the app, and the small condition language
//  its files use to finish a step or show a note. A condition is a
//  one-key JSON object: {"has": "spaces"}, {"increased": "chats"},
//  {"surface": "workflows"}, {"filled": "chatInput"}, {"model": "smallLocal"},
//  {"permission": "calendar"}, {"lessonDone": "start-a-chat"}, and
//  {"all": [...]}, {"any": [...]}, {"not": {...}} to combine them.
//

import Foundation

/// A read of everything conditions look at, taken by the host.
struct LessonSnapshot: Equatable, Sendable {
    struct Model: Equatable, Sendable {
        var id: String
        var displayName: String
        var kinds: Set<LessonModelKind>
    }

    var surface: LessonSurface = .home
    var fields: [LessonField: String] = [:]
    /// The model selected where the person is; nil when there is none.
    var model: Model?
    var grantedPermissions: Set<SystemPermission> = []
    var counts: [LessonCount: Int] = [:]

    func count(_ count: LessonCount) -> Int { counts[count] ?? 0 }
}

indirect enum LessonCondition: Codable, Equatable, Sendable {
    case has(LessonCount)
    case increased(LessonCount)
    case surface(LessonSurface)
    case filled(LessonField)
    case model(LessonModelKind)
    case permission(SystemPermission)
    case lessonDone(String)
    case all([LessonCondition])
    case any([LessonCondition])
    case not(LessonCondition)

    private enum CodingKeys: String, CodingKey {
        case has, increased, surface, filled, model, permission, lessonDone, all, any, not
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard c.allKeys.count == 1, let key = c.allKeys.first else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "a condition has exactly one key"))
        }
        switch key {
        case .has: self = .has(try c.decode(LessonCount.self, forKey: key))
        case .increased: self = .increased(try c.decode(LessonCount.self, forKey: key))
        case .surface: self = .surface(try c.decode(LessonSurface.self, forKey: key))
        case .filled: self = .filled(try c.decode(LessonField.self, forKey: key))
        case .model: self = .model(try c.decode(LessonModelKind.self, forKey: key))
        case .permission: self = .permission(try c.decode(SystemPermission.self, forKey: key))
        case .lessonDone: self = .lessonDone(try c.decode(String.self, forKey: key))
        case .all: self = .all(try c.decode([LessonCondition].self, forKey: key))
        case .any: self = .any(try c.decode([LessonCondition].self, forKey: key))
        case .not: self = .not(try c.decode(LessonCondition.self, forKey: key))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .has(let v): try c.encode(v, forKey: .has)
        case .increased(let v): try c.encode(v, forKey: .increased)
        case .surface(let v): try c.encode(v, forKey: .surface)
        case .filled(let v): try c.encode(v, forKey: .filled)
        case .model(let v): try c.encode(v, forKey: .model)
        case .permission(let v): try c.encode(v, forKey: .permission)
        case .lessonDone(let v): try c.encode(v, forKey: .lessonDone)
        case .all(let v): try c.encode(v, forKey: .all)
        case .any(let v): try c.encode(v, forKey: .any)
        case .not(let v): try c.encode(v, forKey: .not)
        }
    }

    /// Whether the condition holds. `baseline` holds the counts taken when
    /// the step began, for `increased`; `completed` the finished lessons.
    func holds(
        in snapshot: LessonSnapshot, baseline: [LessonCount: Int] = [:], completed: Set<String> = []
    ) -> Bool {
        switch self {
        case .has(let count): return snapshot.count(count) > 0
        case .increased(let count): return snapshot.count(count) > (baseline[count] ?? snapshot.count(count))
        case .surface(let surface): return snapshot.surface == surface
        case .filled(let field):
            return !(snapshot.fields[field] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .model(let kind):
            guard let model = snapshot.model else { return kind == .none }
            return model.kinds.contains(kind)
        case .permission(let permission): return snapshot.grantedPermissions.contains(permission)
        case .lessonDone(let id): return completed.contains(id)
        case .all(let conditions): return conditions.allSatisfy { $0.holds(in: snapshot, baseline: baseline, completed: completed) }
        case .any(let conditions): return conditions.contains { $0.holds(in: snapshot, baseline: baseline, completed: completed) }
        case .not(let condition): return !condition.holds(in: snapshot, baseline: baseline, completed: completed)
        }
    }

    /// The counts `increased` compares against, so the runner can record
    /// them when the step begins.
    var countsToBaseline: Set<LessonCount> {
        switch self {
        case .increased(let count): return [count]
        case .all(let conditions), .any(let conditions): return conditions.reduce(into: []) { $0.formUnion($1.countsToBaseline) }
        case .not(let condition): return condition.countsToBaseline
        default: return []
        }
    }

    /// Every lesson id the condition names, for catalog validation.
    var lessonIds: Set<String> {
        switch self {
        case .lessonDone(let id): return [id]
        case .all(let conditions), .any(let conditions): return conditions.reduce(into: []) { $0.formUnion($1.lessonIds) }
        case .not(let condition): return condition.lessonIds
        default: return []
        }
    }
}

// MARK: - Model kinds

@MainActor
enum LessonModelReading {
    /// Parameters in billions from a picker label like "7B", "1.7B",
    /// "30B-A3B" or "270M"; nil when the label has no size.
    static func billions(_ label: String?) -> Double? {
        guard let label else { return nil }
        let scanner = Scanner(string: label.uppercased())
        scanner.charactersToBeSkipped = nil
        _ = scanner.scanUpToCharacters(from: .decimalDigits)
        guard let value = scanner.scanDouble() else { return nil }
        if scanner.scanString("B") != nil { return value }
        if scanner.scanString("M") != nil { return value / 1000 }
        if scanner.scanString("T") != nil { return value * 1000 }
        return nil
    }

    static func kinds(
        of item: ModelPickerItem, encryptedChatEnabled: Bool = OsaurusRouter.isEncryptedChatEnabled
    ) -> Set<LessonModelKind> {
        var kinds: Set<LessonModelKind> = []
        switch item.source {
        case .foundation:
            kinds.insert(.foundation)
        case .local, .imageGeneration:
            kinds.insert(.local)
            if let size = billions(item.parameterCount), size < 4 { kinds.insert(.smallLocal) }
        case .remote(_, let providerId):
            kinds.insert(.remote)
            if providerId == RemoteProviderManager.osaurusRouterProviderId { kinds.insert(.osaurusCloud) }
        }
        if item.goesEncrypted(enabled: encryptedChatEnabled) { kinds.insert(.encrypted) }
        if item.supportsToolCalling == false { kinds.insert(.noTools) }
        return kinds
    }

    /// What a model offers for Effort and where it is set. `levels` are the
    /// effort ids its Effort column lists, nil without one; `hasThinking`
    /// is a Thinking on/off row; `effort` is the level in use; `resolved`
    /// is false while a local bundle is still being read, so nothing is
    /// claimed about it yet.
    static func effortKinds(
        levels: [String]?, hasThinking: Bool, effort: String?, resolved: Bool = true
    ) -> Set<LessonModelKind> {
        let thinkingLevels = (levels ?? []).filter { !DeclaredReasoningEffort.isOffEffort($0) }
        if thinkingLevels.count >= 2 {
            var kinds: Set<LessonModelKind> = [.effortLevels]
            switch effort?.lowercased() {
            case let value? where DeclaredReasoningEffort.isOffEffort(value): kinds.insert(.effortNone)
            case "low": kinds.insert(.lightEffort)
            case "high", "xhigh", "max", "ultra": kinds.insert(.highEffort)
            default: break
            }
            return kinds
        }
        if thinkingLevels.count == 1 || hasThinking { return [.thinkingOnly] }
        return resolved ? [.noEffort] : []
    }

    /// The largest downloaded chat model, by parameter count.
    static func largestLocal(in items: [ModelPickerItem]) -> ModelPickerItem? {
        items
            .filter {
                guard case .local = $0.source else { return false }
                return $0.isMLXFormat && $0.isLikelyChatCapable
            }
            .max { (billions($0.parameterCount) ?? 0) < (billions($1.parameterCount) ?? 0) }
    }
}
