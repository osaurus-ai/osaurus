//
//  GuideReferenceTests.swift
//  OsaurusCoreTests
//
//  Keeps the bundled guide honest about the app it describes:
//
//   * Every `Settings → …` path starts at a sidebar group or tab that
//     exists, and a path that ends on a **bold** control names a row of
//     `SettingsSearchIndex` (the catalog search and the Configurator read).
//   * Every backticked `section.key` names a key `ConfigManifest` accepts,
//     so the Configurator never learns a key from the guide that
//     `osaurus_config` would then refuse.
//

import Foundation
import Testing

@testable import OsaurusCore

struct GuideReferenceTests {

    /// On-screen labels the guide points at that are not catalog rows: a
    /// section heading, a sheet option, an automation action and a stat.
    private static let inPageLabels: Set<String> = [
        "file history",
        "accept messages sent through apps",
        "run workflow",
        "received",
    ]

    private struct Path {
        let topic: String
        let segments: [String]
        let boldControl: String?
    }

    private static func settingsPaths() -> [Path] {
        let segment = #"(?:\*\*[^*\n]+\*\*|[A-Z0-9][\w'’+-]*(?: (?:&|[A-Z0-9][\w'’+-]*))*)"#
        let pattern = #"(?<![A-Za-z] )\bSettings\s*→\s*"# + segment + #"(?:\s*→\s*"# + segment + #")*"#
        let regex = try! NSRegularExpression(pattern: pattern)
        var paths: [Path] = []
        for topic in OsaurusGuide.topics {
            let body = topic.body as NSString
            for match in regex.matches(in: topic.body, range: NSRange(location: 0, length: body.length)) {
                let raw = body.substring(with: match.range)
                let parts = raw.components(separatedBy: "→").dropFirst().map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                guard let last = parts.last else { continue }
                let bold = last.hasPrefix("**") && last.hasSuffix("**") && last.count > 4
                paths.append(
                    Path(
                        topic: topic.id,
                        segments: parts.map { $0.replacingOccurrences(of: "**", with: "") },
                        boldControl: bold ? String(last.dropFirst(2).dropLast(2)) : nil))
            }
        }
        return paths
    }

    @Test
    func settingsPathsStartAtAPlaceInTheSidebar() {
        let sidebar = Set(
            ManagementSection.allCases.flatMap { $0.tabs.map { $0.label.lowercased() } }
                + ManagementSection.allCases.map { $0.title.lowercased() }.filter { !$0.isEmpty })
        var parentOfChild: [String: String] = [:]
        for tab in ManagementTab.allCases {
            if let parent = tab.parent { parentOfChild[tab.label.lowercased()] = parent.label.lowercased() }
        }
        let paths = Self.settingsPaths()
        #expect(paths.count > 50, "path extraction found only \(paths.count) Settings paths")
        for path in paths {
            let segments = path.segments.map { $0.lowercased() }
            let shown = "Settings → " + path.segments.joined(separator: " → ")
            #expect(
                sidebar.contains(segments.first ?? ""),
                "\(path.topic): \(shown) starts at '\(segments.first ?? "")', which is not a row or group in the Settings sidebar"
            )
            for (previous, segment) in zip(segments, segments.dropFirst()) {
                guard let parent = parentOfChild[segment], sidebar.contains(previous), previous != parent
                else { continue }
                Issue.record("\(path.topic): \(shown) opens '\(segment)' from '\(previous)'; it lives under '\(parent)'")
            }
        }
    }

    @Test
    func boldControlsAtTheEndOfASettingsPathAreInTheCatalog() {
        var names = Set<String>()
        for entry in SettingsSearchIndex.entries {
            names.insert(entry.title.lowercased())
            if !entry.section.isEmpty { names.insert(entry.section.lowercased()) }
        }
        func resolves(_ control: String) -> Bool {
            let name = control.lowercased()
            if names.contains(name) || Self.inPageLabels.contains(name) { return true }
            return names.contains { $0.hasPrefix(name + " (") }
        }
        let controls = Self.settingsPaths().compactMap { path in path.boldControl.map { (path, $0) } }
        #expect(controls.count > 10, "path extraction found only \(controls.count) bold controls")
        for (path, control) in controls {
            #expect(
                resolves(control),
                "\(path.topic): Settings → \(path.segments.joined(separator: " → ")) ends on '\(control)', which no catalog row is titled"
            )
        }
    }

    /// Walks `a.b[].c` through `ConfigManifest.knownKeys`. A `<placeholder>`
    /// segment matches any key, and a path that reaches a free-form map or
    /// a scalar stops checking there.
    static func resolvesConfigPath(_ segments: [String], from path: String = "") -> Bool {
        guard let first = segments.first else { return true }
        guard let keys = ConfigManifest.knownKeys[path] else { return path != "" }
        let rest = Array(segments.dropFirst())
        let candidates = first.hasPrefix("<") ? Array(keys) : (keys.contains(first) ? [first] : [])
        return candidates.contains { key in
            let next = path.isEmpty ? key : "\(path).\(key)"
            let item = ConfigManifest.knownKeys["\(next)[]"] != nil ? "\(next)[]" : next
            return resolvesConfigPath(rest, from: item)
        }
    }

    @Test
    func configPathWalkerAcceptsRealKeysAndRefusesMadeUpOnes() {
        #expect(Self.resolvesConfigPath(["agents", "capabilities", "calculator_enabled"]))
        #expect(Self.resolvesConfigPath(["channels", "<platform>", "routing"]))
        #expect(Self.resolvesConfigPath(["memory", "budget_tokens"]))
        #expect(!Self.resolvesConfigPath(["memory", "budget"]))
        #expect(!Self.resolvesConfigPath(["agents", "capabilities", "made_up_enabled"]))
        #expect(!Self.resolvesConfigPath(["server", "port"]))
    }

    /// `chat.json` and friends are store filenames, not keys.
    private static let fileExtensions: Set<String> = ["json", "yaml", "yml", "md", "db", "sqlite"]

    @Test
    func backtickedConfigKeysResolveInTheManifest() throws {
        let sections = ConfigManifest.knownKeys[""] ?? []
        let regex = try NSRegularExpression(pattern: #"`([a-z_]+(?:\[\])?(?:\.(?:[a-z_]+|<[a-z_]+>)(?:\[\])?)+)`"#)
        var checked = 0
        for topic in OsaurusGuide.topics {
            let body = topic.body as NSString
            for match in regex.matches(in: topic.body, range: NSRange(location: 0, length: body.length)) {
                let token = body.substring(with: match.range(at: 1))
                let segments = token.replacingOccurrences(of: "[]", with: "").components(separatedBy: ".")
                guard let section = segments.first, sections.contains(section),
                    !Self.fileExtensions.contains(segments.last ?? "")
                else { continue }
                checked += 1
                #expect(
                    Self.resolvesConfigPath(segments),
                    "\(topic.id): `\(token)` is not a key osaurus_config accepts")
            }
        }
        #expect(checked > 20, "only \(checked) config keys found in the guide")
    }
}
