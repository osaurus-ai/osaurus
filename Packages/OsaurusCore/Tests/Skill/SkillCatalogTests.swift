//
//  SkillCatalogTests.swift
//  OsaurusCoreTests
//
//  The skills catalog reads `SKILL.md` folders out of a repository snapshot
//  into entries, ranks them on device, remembers which collections are on,
//  and adds a skill with every file it ships, beside any same-named skill.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct SkillCatalogTests {

    // MARK: - Bundled list

    @Test
    func bundledListShipsLicensedCollectionsAndResolvableFeaturedIds() throws {
        let list = SkillCatalogBundledList.load()
        let repos = Set(list.collections.map(\.id))
        #expect(repos.contains("anthropics/claude-plugins-official"))
        #expect(repos.contains("anthropics/skills"))
        #expect(!repos.contains("openai/skills"))
        #expect(list.collections.allSatisfy { $0.isBundled && $0.enabled && $0.license != nil })
        let packs = list.collections.filter { $0.shape == .packs }
        #expect(packs.map(\.id) == ["anthropics/claude-plugins-official"])
        // Featured ids name a skill folder inside a bundled collection.
        for id in list.featured {
            #expect(repos.contains { id.hasPrefix($0 + "/") }, "featured id outside the catalog: \(id)")
        }
    }

    // MARK: - Indexing

    @Test
    func walkerFindsNestedSkillsAndSkipsExcludedAndVendoredFolders() throws {
        let snapshot = try Self.makeSnapshot([
            "skills/pdf/SKILL.md": Self.skillMarkdown(name: "pdf", description: "Fill PDF forms"),
            "skills/pdf/forms.md": "# Forms",
            "skills/pdf/scripts/fill.py": "print(1)",
            "skills/engineering/tdd/SKILL.md": Self.skillMarkdown(name: "tdd", description: "Red, green, refactor"),
            "skills/in-progress/draft/SKILL.md": Self.skillMarkdown(name: "draft", description: "Not ready"),
            "node_modules/dep/SKILL.md": Self.skillMarkdown(name: "dep", description: "Vendored"),
            "template/SKILL.md": Self.skillMarkdown(name: "template", description: "Template"),
        ])
        defer { snapshot.cleanup() }
        let collection = SkillCatalogCollection(
            repo: "Example/Skills", title: "Example", publisher: "Example Co", shape: .skills,
            license: "MIT", excludePaths: ["skills/in-progress", "template"], defaultCategory: "development")

        let entries = SkillCatalogIndexer.skillEntries(in: snapshot, collection: collection, commit: "abc123")

        #expect(entries.map(\.path) == ["skills/engineering/tdd", "skills/pdf"])
        let pdf = try #require(entries.first { $0.slug == "pdf" })
        #expect(pdf.id == "example/skills/skills/pdf")
        #expect(pdf.files == ["forms.md", "scripts/fill.py"])
        #expect(pdf.runsCode)
        #expect(pdf.license == "MIT")
        #expect(pdf.publisher == "Example Co")
        #expect(pdf.category == "development")
        #expect(pdf.commit == "abc123")
        let tdd = try #require(entries.first { $0.slug == "tdd" })
        #expect(tdd.category == "engineering")
        #expect(!tdd.runsCode)
    }

    @Test
    func scopedWalkReadsOnlyTheLinkedFolder() throws {
        let snapshot = try Self.makeSnapshot([
            "skills/pdf/SKILL.md": Self.skillMarkdown(name: "pdf", description: "PDF"),
            "skills/docx/SKILL.md": Self.skillMarkdown(name: "docx", description: "Word"),
        ])
        defer { snapshot.cleanup() }
        let collection = SkillCatalogCollection(repo: "a/b", title: "b", publisher: "a", shape: .skills)
        let entries = SkillCatalogIndexer.skillEntries(
            in: snapshot, collection: collection, commit: "c", under: "skills/docx")
        #expect(entries.map(\.slug) == ["docx"])
    }

    @Test
    func contentHashMovesOnlyWhenTheSkillsFilesChange() throws {
        let snapshot = try Self.makeSnapshot([
            "s/SKILL.md": Self.skillMarkdown(name: "s", description: "d"),
            "s/references/a.md": "A",
        ])
        defer { snapshot.cleanup() }
        let folder = try #require(snapshot.folder("s"))
        let first = SkillCatalogIndexer.contentHash(of: folder)
        #expect(first == SkillCatalogIndexer.contentHash(of: folder))
        try "B".write(to: folder.appendingPathComponent("references/a.md"), atomically: true, encoding: .utf8)
        #expect(first != SkillCatalogIndexer.contentHash(of: folder))
    }

    @Test
    func snapshotRefusesPathsOutsideTheRepository() throws {
        let snapshot = try Self.makeSnapshot(["s/SKILL.md": Self.skillMarkdown(name: "s", description: "d")])
        defer { snapshot.cleanup() }
        #expect(snapshot.folder("s") != nil)
        #expect(snapshot.folder("../") == nil)
        #expect(snapshot.folder("../../etc") == nil)
    }

    // MARK: - Search

    @Test
    func searchRanksNameOverDescriptionAndRequiresEveryTerm() {
        let entries = [
            Self.entry("pdf", summary: "Read and fill PDF forms"),
            Self.entry("forms-helper", summary: "Generic form tooling"),
            Self.entry("docx", summary: "Word documents, can export to pdf"),
        ]
        let pdf = SkillCatalogSearch.search("pdf", in: entries).map(\.entry.slug)
        #expect(pdf == ["pdf", "docx"])
        let both = SkillCatalogSearch.search("pdf forms", in: entries).map(\.entry.slug)
        #expect(both == ["pdf"])
        #expect(SkillCatalogSearch.search("", in: entries).isEmpty)
        // Prefixes count, so typing is forgiving.
        #expect(SkillCatalogSearch.search("doc", in: entries).first?.entry.slug == "docx")
    }

    // MARK: - Settings and install state

    @Test
    func collectionChoicesPersistAndUserCollectionsCanBeRemoved() async throws {
        try await Self.withTempStorage {
            let service = SkillCatalogService(bundledList: Self.bundledFixture)
            #expect(service.collections.map(\.enabled) == [true])
            service.setCollection("example/skills", enabled: false)
            service.agentSuggestionsEnabled = false

            let reloaded = SkillCatalogService(bundledList: Self.bundledFixture)
            #expect(reloaded.collections.first?.enabled == false)
            #expect(reloaded.agentSuggestionsEnabled == false)
            #expect(reloaded.suggestions(for: "pdf", limit: 2).isEmpty)

            let preview = SkillCatalogLinkPreview(
                collection: SkillCatalogCollection(repo: "Someone/More", title: "More", publisher: "Someone", shape: .skills),
                entries: [], isScoped: false)
            reloaded.keepCollection(from: preview)
            #expect(reloaded.collections.map(\.id) == ["example/skills", "someone/more"])
            #expect(reloaded.collections.last?.isBundled == false)
            reloaded.removeCollection("someone/more")
            #expect(SkillCatalogService(bundledList: Self.bundledFixture).collections.count == 1)
        }
    }

    @Test
    func cachedIndexFeedsBrowseAddedStateAndUpdates() async throws {
        try await Self.withTempStorage {
            var entry = Self.entry("pdf", summary: "PDF forms")
            entry.contentHash = "new-hash"
            SkillCatalogStore.saveIndex(
                SkillCatalogIndex(
                    repo: "Example/Skills", commit: "c2", branch: "c2", checkedAt: Date(),
                    entries: [entry, Self.entry("docx", summary: "Word")], packs: [:]))
            let service = SkillCatalogService(bundledList: Self.bundledFixture)
            service.loadCachedIndexes()
            #expect(service.entries.count == 2)
            #expect(service.featured.map(\.slug) == ["pdf"])
            #expect(service.suggestions(for: "pdf", limit: 2).map(\.slug) == ["pdf"])
            #expect(!service.isAdded(entry))

            // A skill added from this folder at an older hash shows as added
            // with an update, and drops out of agent suggestions.
            let folder = try Self.makeSkillFolder(name: "pdf", extraFiles: ["forms.md": "# Forms"])
            defer { try? FileManager.default.removeItem(at: folder) }
            let installed = try await SkillManager.shared.installSkill(
                fromDirectory: folder,
                source: SkillSource(repo: "Example/Skills", path: entry.path, commit: "c1", contentHash: "old-hash"))
            #expect(service.isAdded(entry))
            #expect(service.installedSkill(for: entry)?.id == installed.id)
            #expect(service.hasUpdate(installed))
            #expect(service.skillsWithUpdates.map(\.id) == [installed.id])
            #expect(service.suggestions(for: "pdf", limit: 2).isEmpty)
        }
    }

    @Test
    func installKeepsEveryPackageFileAndSitsBesideASameNamedSkill() async throws {
        try await Self.withTempStorage {
            let mine = try await SkillManager.shared.create(
                name: "pdf", description: "My own PDF notes", instructions: "Mine")
            let folder = try Self.makeSkillFolder(
                name: "pdf",
                extraFiles: ["forms.md": "# Forms", "scripts/fill.py": "print(1)", "LICENSE.txt": "MIT"])
            defer { try? FileManager.default.removeItem(at: folder) }

            let added = try await SkillManager.shared.installSkill(
                fromDirectory: folder, source: SkillSource(repo: "Example/Skills", path: "skills/pdf"),
                besideExisting: true)

            #expect(added.id != mine.id)
            #expect(added.directoryName == "pdf-2")
            let dir = SkillStore.skillDirectory(for: added)
            for file in ["SKILL.md", "forms.md", "scripts/fill.py", "LICENSE.txt"] {
                #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(file).path), "\(file)")
            }
            let reloaded = try #require(SkillManager.shared.skill(for: added.id))
            #expect(reloaded.source?.repo == "Example/Skills")
            #expect(SkillManager.shared.skill(for: mine.id)?.instructions == "Mine")

            // Without the option a taken folder still refuses, as before.
            await #expect(throws: SkillFileError.self) {
                _ = try await SkillManager.shared.installSkill(fromDirectory: folder)
            }
        }
    }

    // MARK: - Fixtures

    static let bundledFixture = SkillCatalogBundledList(
        version: 1,
        collections: [
            SkillCatalogCollection(
                repo: "Example/Skills", title: "Example", publisher: "Example Co", shape: .skills, isBundled: true)
        ],
        featured: ["example/skills/skills/pdf"])

    static func entry(_ slug: String, summary: String) -> SkillCatalogEntry {
        SkillCatalogEntry(
            kind: .skill, repo: "Example/Skills", path: "skills/\(slug)", name: slug, summary: summary,
            category: nil, publisher: "Example Co", license: "MIT", compatibility: nil, allowedTools: nil,
            keywords: [], runsCode: false, files: [], skillCount: nil, packExtras: nil, commit: "c1",
            contentHash: "h-\(slug)", homepage: nil)
    }

    static func skillMarkdown(name: String, description: String) -> String {
        "---\nname: \(name)\ndescription: \(description)\n---\n\n# \(name)\n\nDo the thing.\n"
    }

    static func makeSnapshot(_ files: [String: String]) throws -> SkillCatalogSnapshot {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(
            "catalog-test-\(UUID().uuidString)", isDirectory: true)
        let root = work.appendingPathComponent("repo-main", isDirectory: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return SkillCatalogSnapshot(root: root, workDirectory: work)
    }

    static func makeSkillFolder(name: String, extraFiles: [String: String]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "catalog-skill-\(UUID().uuidString)/\(name)", isDirectory: true)
        var files = extraFiles
        files["SKILL.md"] = skillMarkdown(name: name, description: "Fill PDF forms")
        for (path, text) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return folder
    }

    static func withTempStorage(_ body: @Sendable @MainActor () async throws -> Void) async throws {
        try await StoragePathsTestLock.shared.run {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-skill-catalog-\(UUID().uuidString)")
            let previousRoot = OsaurusPaths.overrideRoot
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            OsaurusPaths.overrideRoot = root
            await SkillManager.shared.refresh()
            let result: Result<Void, Error>
            do {
                try await body()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            OsaurusPaths.overrideRoot = previousRoot
            try? FileManager.default.removeItem(at: root)
            await SkillManager.shared.refresh()
            try result.get()
        }
    }
}

/// Reads the real bundled collections from GitHub. Opt in with
/// `OSAURUS_LIVE_CATALOG=1`; it uses the network and GitHub's rate limit.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OSAURUS_LIVE_CATALOG"] == "1"))
struct SkillCatalogLiveTests {
    @Test
    func everyBundledCollectionIndexes() async throws {
        let github = await GitHubSkillService.shared
        for collection in SkillCatalogBundledList.load().collections {
            let index = try await SkillCatalogService.index(collection, github: github, cached: nil)
            print("[catalog-live] \(collection.repo) commit=\(index.commit.prefix(8)) entries=\(index.entries.count)")
            #expect(!index.entries.isEmpty, "\(collection.repo)")
        }
    }
}
