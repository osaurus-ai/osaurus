//
//  WorkflowCollectionTests.swift
//  osaurusTests
//
//  The library's data: faces derived from a workflow's words, where a
//  workflow came from, collections and their store, and records written
//  before any of it existed.
//

import Foundation
import Testing

@testable import OsaurusCore

private func installed(_ name: String = "Intake", tags: [String] = []) -> InstalledWorkflow {
    InstalledWorkflow(template: WF.template(WF.intake(), name: name), bindings: InstallBindings(), tags: tags)
}

private func roundTrip<T: Codable>(_ value: T) throws -> T {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(T.self, from: encoder.encode(value))
}

@Suite("Workflow faces")
struct WorkflowFaceTests {
    @Test
    func derivesFromNameThenTagsThenSummary() {
        #expect(WorkflowFace.derived(name: "Weekly Finance Report", tags: [], summary: nil).glyph == "dollarsign.circle")
        #expect(WorkflowFace.derived(name: "Inbox Triage", tags: [], summary: nil).glyph == "envelope")
        #expect(WorkflowFace.derived(name: "Thing", tags: ["photos"], summary: nil).glyph == "photo")
        #expect(WorkflowFace.derived(name: "Thing", tags: [], summary: "Turns a podcast into notes").glyph == "waveform")
    }

    @Test
    func wordBoundariesKeepShortKeywordsHonest() {
        // "read" must not match the ad keyword, nor "device" the dev one.
        #expect(WorkflowFace.derived(name: "Read Later", tags: [], summary: nil).glyph != "paintpalette")
        #expect(WorkflowFace.derived(name: "Device Check", tags: [], summary: nil).glyph != "chevron.left.forwardslash.chevron.right")
        #expect(WorkflowFace.derived(name: "Ad Variants", tags: [], summary: nil).glyph == "paintpalette")
    }

    @Test
    func unknownWordsGetTheFallbackAndAStableColor() {
        let a = WorkflowFace.derived(name: "Zebra Quux", tags: [], summary: nil)
        let b = WorkflowFace.derived(name: "Zebra Quux", tags: [], summary: nil)
        #expect(a.glyph == WorkflowFace.fallbackGlyph)
        #expect(a == b)
        #expect(a.color != .gray)
    }

    @Test
    func thePersonsPickWins() {
        var w = installed("Weekly Finance Report")
        #expect(w.face.glyph == "dollarsign.circle")
        w.glyph = "star"
        w.color = .pink
        #expect(w.face == WorkflowFace(glyph: "star", color: .pink))
    }
}

@Suite("Workflow origin")
struct WorkflowOriginTests {
    private let starter = UUID()

    private func infer(
        source: InstalledWorkflow.Source? = nil, templateID: UUID = UUID(), author: String? = nil,
        publishedHere: Bool = false, own: Set<String> = []
    ) -> WorkflowOrigin {
        WorkflowOrigin.inferred(
            source: source, templateID: templateID, authorAddress: author, starterTemplateIDs: [starter],
            publishedHere: publishedHere, isOwnAddress: { own.contains($0) })
    }

    @Test
    func infersFromWhatTheRecordKnows() {
        #expect(infer(templateID: starter) == .starter)
        #expect(infer() == .mine)
        #expect(infer(author: "0xme", own: ["0xme"]) == .mine)
        #expect(infer(author: "0xsomeone") == .file)
        #expect(infer(author: "0xsomeone", publishedHere: true) == .mine)
    }
}

@Suite("Library records")
struct LibraryRecordTests {
    @Test
    func oldInstalledRecordsDecodeWithoutTheNewFields() throws {
        var w = installed()
        w.collectionID = nil
        let decoded = try roundTrip(w)
        #expect(decoded.collectionID == nil)
        #expect(decoded.origin == nil)
        #expect(decoded.glyph == nil)
        #expect(decoded.color == nil)
    }

    @Test
    func newFieldsSurviveARoundTrip() throws {
        var w = installed()
        let collection = UUID()
        w.collectionID = collection
        w.origin = .file
        w.glyph = "star"
        w.color = .teal
        let decoded = try roundTrip(w)
        #expect(decoded.collectionID == collection)
        #expect(decoded.origin == .file)
        #expect(decoded.face == WorkflowFace(glyph: "star", color: .teal))
    }

    @Test
    func unknownColorAndOriginFallBackInsteadOfFailing() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try JSONSerialization.jsonObject(with: encoder.encode(installed())) as! [String: Any]
        object["color"] = "chartreuse"
        object["origin"] = "somewhere"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(InstalledWorkflow.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.color == nil)
        #expect(decoded.origin == nil)
    }

    @Test
    func collectionsDecodeTolerantly() throws {
        let json = #"[{"id":"\#(UUID().uuidString)","name":"Finance","color":"chartreuse"}]"#
        let decoded = try JSONDecoder().decode([WorkflowCollection].self, from: Data(json.utf8))
        #expect(decoded.first?.color == .blue)
        #expect(decoded.first?.glyph == WorkflowCollection.defaultGlyph)
    }

    @Test
    func collectionNamesAreTrimmedAndCapped() {
        #expect(WorkflowCollection.cleanedName("   ") == nil)
        #expect(WorkflowCollection.cleanedName("  Finance ") == "Finance")
        #expect(WorkflowCollection.cleanedName(String(repeating: "x", count: 80))?.count == WorkflowCollection.maximumNameLength)
    }
}

@MainActor
@Suite("Workflow collection store")
struct WorkflowCollectionStoreTests {
    private func url() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("collections-\(UUID().uuidString).json")
    }

    @Test
    func createKeepsNamesUniqueAndColorsVaried() {
        let store = WorkflowCollectionStore(fileURL: nil)
        let a = store.create(name: "Finance")
        let b = store.create(name: "finance")
        #expect(a.name == "Finance")
        #expect(b.name == "finance 2")
        #expect(a.color != b.color)
        #expect(store.collections.map(\.id) == [a.id, b.id])
    }

    @Test
    func renameKeepsUniqueAndIgnoresBlank() {
        let store = WorkflowCollectionStore(fileURL: nil)
        let a = store.create(name: "Finance")
        let b = store.create(name: "Photos")
        store.rename(b.id, to: "Finance")
        #expect(store.collection(id: b.id)?.name == "Finance 2")
        store.rename(a.id, to: "   ")
        #expect(store.collection(id: a.id)?.name == "Finance")
        store.rename(a.id, to: "Finance")
        #expect(store.collection(id: a.id)?.name == "Finance")
    }

    @Test
    func deleteReleasesMembers() {
        var released: [UUID] = []
        let store = WorkflowCollectionStore(fileURL: nil, releaseMembers: { released.append($0) })
        let a = store.create(name: "Finance")
        store.delete(a.id)
        #expect(store.collections.isEmpty)
        #expect(released == [a.id])
        store.delete(a.id)
        #expect(released == [a.id])
    }

    @Test
    func persistsOrderLookAndReloads() {
        let file = url()
        defer { try? FileManager.default.removeItem(at: file) }
        let store = WorkflowCollectionStore(fileURL: file)
        let a = store.create(name: "A")
        let b = store.create(name: "B")
        let c = store.create(name: "C")
        store.move(c.id, to: 0)
        store.setLook(a.id, glyph: "star", color: .pink)
        let reloaded = WorkflowCollectionStore(fileURL: file)
        #expect(reloaded.collections.map(\.id) == [c.id, a.id, b.id])
        #expect(reloaded.collection(id: a.id)?.face == WorkflowFace(glyph: "star", color: .pink))
    }
}
