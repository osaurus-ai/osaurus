//
//  EvalRunnerSkillSeeding.swift
//  OsaurusEvalsKit
//
//  `seedSkillsDirectory` and `seedCatalog` fixtures: install a committed
//  skill library (and serve a committed catalog collection) through the
//  production SkillManager / SkillCatalogService paths for one case, then
//  remove everything the case added.
//

import Foundation
import OsaurusCore

extension EvalRunner {
    /// What a case seeded, for `removeSeededSkills`.
    struct SeededSkills: Sendable {
        var skillIds: [UUID] = []
        var catalogRepo: String?

        var isEmpty: Bool { skillIds.isEmpty && catalogRepo == nil }
    }

    /// Install and index every package in `seedSkillsDirectory`, and serve
    /// `seedCatalog` as a catalog collection. On failure everything already
    /// seeded is removed and the error is returned for the case notes.
    static func applySeedSkills(_ fixtures: EvalCase.Fixtures) async -> (seeded: SeededSkills, error: String?) {
        var seeded = SeededSkills()
        if let relative = fixtures.seedSkillsDirectory, !relative.isEmpty {
            guard let folder = fixtureDirectory(relative) else {
                return (seeded, "seedSkillsDirectory '\(relative)' not found")
            }
            for package in skillPackages(in: folder) {
                do {
                    let skill = try await SkillManager.shared.installSkill(fromDirectory: package, besideExisting: true)
                    seeded.skillIds.append(skill.id)
                    // Indexed here, not by the manager's detached task, so
                    // the case never searches a half-built index.
                    await SkillSearchService.shared.indexSkill(skill)
                } catch {
                    await removeSeededSkills(seeded)
                    return (SeededSkills(), "seed skill '\(package.lastPathComponent)' failed: \(error.localizedDescription)")
                }
            }
        }
        if let catalog = fixtures.seedCatalog {
            guard let folder = fixtureDirectory(catalog.directory) else {
                await removeSeededSkills(seeded)
                return (SeededSkills(), "seedCatalog directory '\(catalog.directory)' not found")
            }
            let collection = SkillCatalogCollection(
                repo: catalog.repo,
                title: catalog.repo,
                publisher: catalog.publisher ?? String(catalog.repo.split(separator: "/").first ?? ""),
                shape: .skills
            )
            let count = await MainActor.run { SkillCatalogService.shared.serveLocally(collection, from: folder) }
            seeded.catalogRepo = catalog.repo
            if count == 0 {
                await removeSeededSkills(seeded)
                return (SeededSkills(), "seedCatalog '\(catalog.directory)' lists no skills")
            }
        }
        return (seeded, nil)
    }

    /// Delete the seeded skills and any skill the case added from the seeded
    /// catalog, and stop serving that catalog.
    static func removeSeededSkills(_ seeded: SeededSkills) async {
        guard !seeded.isEmpty else { return }
        var ids = seeded.skillIds
        if let repo = seeded.catalogRepo?.lowercased() {
            let added = await MainActor.run { () -> [UUID] in
                SkillCatalogService.shared.stopServingLocally(repo: repo)
                return SkillManager.shared.skills.filter { $0.source?.repo.lowercased() == repo }.map(\.id)
            }
            ids += added
        }
        for id in ids {
            _ = await SkillManager.shared.delete(id: id)
            await SkillSearchService.shared.removeSkill(id: id)
        }
    }

    private static func fixtureDirectory(_ relative: String) -> URL? {
        fixtureContentCandidateURLs(relative).first { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }?.standardizedFileURL
    }

    private static func skillPackages(in folder: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return children
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("SKILL.md").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
