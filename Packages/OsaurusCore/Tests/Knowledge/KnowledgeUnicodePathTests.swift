//
//  KnowledgeUnicodePathTests.swift
//  OsaurusCoreTests — Knowledge
//
//  An accented file name has two Unicode spellings that look the same: composed
//  (NFC), which models write, and decomposed (NFD), which the index stores.
//  `read_knowledge` must open the document from either one (#3992).
//
//  Goes through the real index, database and tools on a temporary folder.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct KnowledgeUnicodePathTests {
    private static let name = "Carnet/Réunion été.md"
    private static var composed: String { name.precomposedStringWithCanonicalMapping }
    private static var decomposed: String { name.decomposedStringWithCanonicalMapping }

    @Test(arguments: [true, false])
    func readOpensEitherSpelling(storedDecomposed: Bool) async throws {
        try await withGrantedCollection { collection, folder in
            let stored = storedDecomposed ? Self.decomposed : Self.composed
            try seed(folder, stored, "# Exercices\n\nDix minutes par jour.\n")
            _ = await KnowledgeIndexService.shared.indexCollection(collection, force: true)
            // The folder really holds the spelling under test. The index holds
            // the decomposed one either way: `standardizedFileURL` rewrites it.
            let names = try FileManager.default.contentsOfDirectory(
                atPath: folder.appendingPathComponent("Carnet").path)
            #expect(names.map(scalars) == [scalars((stored as NSString).lastPathComponent)])
            let hashes = try KnowledgeDatabase.shared.documentHashes(collectionId: collection.id.uuidString)
            #expect(hashes.keys.map(scalars) == [scalars(Self.decomposed)])

            for requested in [Self.composed, Self.decomposed] {
                for path in [requested, "Notes d'été/\(requested)"] {
                    let result = try await read(path)
                    #expect(!ToolEnvelope.isError(result), "\(result)")
                    #expect(result.contains("Dix minutes par jour."))
                }
            }
        }
    }

    @Test func aDifferentAccentIsStillNotFound() async throws {
        try await withGrantedCollection { collection, folder in
            try seed(folder, Self.decomposed, "# Exercices\n")
            _ = await KnowledgeIndexService.shared.indexCollection(collection, force: true)
            for path in ["Carnet/Reunion ete.md", "Carnet/Rèunion été.md"] {
                let result = try await read(path)
                #expect(ToolEnvelope.isError(result))
                #expect(result.contains("No knowledge document"))
            }
        }
    }

    @Test func anUngrantedCollectionStaysOutOfReach() async throws {
        try await withGrantedCollection { _, folder in
            let other = folder.deletingLastPathComponent().appendingPathComponent("other")
            try seed(other, Self.decomposed, "secret\n")
            let ungranted = await KnowledgeManager.shared.create(name: "Privé", folderPath: other.path)
            _ = await KnowledgeIndexService.shared.indexCollection(ungranted, force: true)
            let results = [try await read(Self.composed), try await read("Privé/\(Self.composed)")]
            await MainActor.run { KnowledgeManager.shared.delete(id: ungranted.id) }
            for result in results {
                #expect(ToolEnvelope.isError(result))
                #expect(!result.contains("secret"))
            }
        }
    }

    @Test func bothSpellingsReachTheSameStalenessTicket() async throws {
        try await withGrantedCollection { collection, folder in
            try seed(folder, Self.decomposed, "# Exercices\n")
            _ = await KnowledgeIndexService.shared.indexCollection(collection, force: true)
            var results: [String] = []
            for path in [Self.composed, Self.decomposed] {
                results.append(
                    try await FlagKnowledgeStaleTool().execute(
                        argumentsJSON: try json(["path": path, "reason": "outdated"])))
            }
            #expect(results[0].contains("Filed ticket"))
            #expect(results[1].contains("already open"))
        }
    }

    /// Editing through the other spelling must not leave the old text indexed.
    @Test func writingThroughTheOtherSpellingKeepsOneIndexedDocument() async throws {
        try await withGrantedCollection { collection, folder in
            try seed(folder, Self.decomposed, "old text\n")
            _ = await KnowledgeIndexService.shared.indexCollection(collection, force: true)
            _ = try await KnowledgeWriteService.shared.write(
                collection: collection, relPath: Self.composed, content: "new text\n",
                runId: "run-1", createdBy: "agent-1", rationale: "fix")
            _ = await KnowledgeIndexService.shared.indexCollection(collection)
            let documents = try KnowledgeDatabase.shared.listDocuments(
                collectionIds: [collection.id.uuidString], limit: 10)
            #expect(documents.count == 1)
            #expect(try await read(Self.composed).contains("new text"))
        }
    }

    @Test func deletingThroughTheOtherSpellingRemovesTheIndexedDocument() async throws {
        try await withGrantedCollection { collection, folder in
            try seed(folder, Self.decomposed, "old text\n")
            _ = await KnowledgeIndexService.shared.indexCollection(collection, force: true)
            let id = collection.id.uuidString
            try KnowledgeDatabase.shared.deleteDocument(collectionId: id, relPath: Self.composed)
            #expect(try KnowledgeDatabase.shared.documentHashes(collectionId: id).isEmpty)
        }
    }

    // MARK: - Helpers

    private func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }

    private func json(_ object: [String: String]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func read(_ path: String) async throws -> String {
        try await ReadKnowledgeTool().execute(argumentsJSON: try json(["path": path]))
    }

    /// Plain POSIX calls keep the exact bytes of the name.
    private func seed(_ folder: URL, _ relPath: String, _ content: String) throws {
        var path = folder.path
        let parts = relPath.components(separatedBy: "/")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for part in parts.dropLast() {
            path += "/" + part
            mkdir(path, 0o755)
        }
        path += "/" + parts[parts.count - 1]
        let file = try #require(fopen(path, "w"))
        fputs(content, file)
        fclose(file)
    }

    /// A temporary collection granted to the running chat through its project.
    private func withGrantedCollection(
        _ body: @Sendable (KnowledgeCollection, URL) async throws -> Void
    ) async throws {
        try await StoragePathsTestLock.shared.run {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("osaurus-knowledge-unicode-\(UUID().uuidString)")
            let folder = root.appendingPathComponent("collection")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            OsaurusPaths.overrideRoot = root
            defer {
                KnowledgeWriteLogDatabase.shared.close()
                KnowledgeDatabase.shared.close()
                OsaurusPaths.overrideRoot = nil
                StorageEncryptionPolicy.shared.invalidateCache()
                StorageKeyManager.shared.wipeCache()
                try? FileManager.default.removeItem(at: root)
            }
            try StorageEncryptionPolicy.shared.setDesiredMode(.plaintext)
            StorageKeyManager.shared.wipeCache()
            try KnowledgeDatabase.shared.open()

            let collection = await KnowledgeManager.shared.create(
                name: "Notes d'été", folderPath: folder.path)
            let project = await MainActor.run {
                var project = ProjectManager.shared.create(name: "Unicode paths")
                project.knowledgeCollectionIds = [collection.id]
                ProjectManager.shared.update(project)
                return project
            }
            let result: Result<Void, any Error>
            do {
                try await ChatExecutionContext.$currentAgentId.withValue(UUID()) {
                    try await ChatExecutionContext.$currentProjectId.withValue(project.id) {
                        try await body(collection, folder)
                    }
                }
                result = .success(())
            } catch { result = .failure(error) }
            await MainActor.run {
                ProjectManager.shared.delete(id: project.id)
                KnowledgeManager.shared.delete(id: collection.id)
            }
            try result.get()
        }
    }
}
