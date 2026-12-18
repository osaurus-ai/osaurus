//
//  DocumentParserShimTests.swift
//  osaurusTests
//
//  Integration tests for the `DocumentParser.parseAll` shim: verifies that
//  the registry is consulted first, that `.emptyContent` from a registered
//  adapter falls through to the legacy switch, and that errors bubble up
//  translated into the legacy `ParseError` surface. Uses the shared
//  registry (register + `unregisterAll` in teardown) so the shim's call
//  site is exactly the one reached from production.
//

import Foundation
import Testing
import UniformTypeIdentifiers

@testable import OsaurusCore

@Suite("DocumentParser.parseAll registry shim", .serialized)
struct DocumentParserShimTests {

    // A fixture-extension adapter so tests don't collide with built-ins.
    private static let fixtureFormatId = "test-fixture-shim"
    private static let fixtureExtension = "fixtureshim"

    private func registerFixture(content: String) {
        DocumentFormatRegistry.shared.register(
            adapter: FixtureAdapter(
                formatId: Self.fixtureFormatId,
                extensions: [Self.fixtureExtension],
                produce: content
            )
        )
    }

    private func cleanUp() {
        DocumentFormatRegistry.shared.unregisterAll(formatId: Self.fixtureFormatId)
    }

    // MARK: - Routing

    @Test func parseAll_routesThroughRegistry_whenAdapterClaims() throws {
        registerFixture(content: "routed-through-registry")
        defer { cleanUp() }

        let url = try writeFile(content: "ignored", ext: Self.fixtureExtension)
        defer { try? FileManager.default.removeItem(at: url) }

        let attachments = try DocumentParser.parseAll(url: url)
        #expect(attachments.count == 1)
        #expect(attachments.first?.documentContent == "routed-through-registry")
    }

    @Test func parseAll_fallsThroughOnEmptyContent() throws {
        // Fixture adapter with empty payload → adapter throws .emptyContent →
        // shim should try the legacy switch, which for an unknown extension
        // surfaces `ParseError.unsupportedFormat`.
        registerFixture(content: "")
        defer { cleanUp() }

        let url = try writeFile(content: "ignored", ext: Self.fixtureExtension)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: DocumentParser.ParseError.self) {
            _ = try DocumentParser.parseAll(url: url)
        }
    }

    @Test func parseAll_preservesLegacyPath_whenNoAdapterMatches() throws {
        // No fixture registered. A plain .txt file still flows through the
        // legacy switch and produces exactly one document attachment.
        let url = try writeFile(content: "legacy path still works", ext: "txt")
        defer { try? FileManager.default.removeItem(at: url) }

        let attachments = try DocumentParser.parseAll(url: url)
        #expect(attachments.count == 1)
        #expect(attachments.first?.documentContent == "legacy path still works")
    }

    @Test func parseAll_timesOutSlowRegistryAdapter() throws {
        DocumentFormatRegistry.shared.register(
            adapter: SlowFixtureAdapter(
                formatId: Self.fixtureFormatId,
                extensions: [Self.fixtureExtension],
                sleepNanoseconds: 2_000_000_000
            )
        )
        defer { cleanUp() }

        let url = try writeFile(content: "ignored", ext: Self.fixtureExtension)
        defer { try? FileManager.default.removeItem(at: url) }

        let start = Date()
        do {
            try DocumentParser.withRegistryAdapterTimeoutForTesting(0.05) {
                _ = try DocumentParser.parseAll(url: url)
            }
            Issue.record("Expected slow adapter to time out")
        } catch let error as DocumentParser.ParseError {
            guard case .readFailed(let reason) = error else {
                Issue.record("Expected readFailed timeout, got \(error)")
                return
            }
            #expect(reason.contains("timed out"))
        }

        #expect(Date().timeIntervalSince(start) < 1.0)
    }

    // MARK: - Bootstrap

    @Test func bootstrap_registersExpectedBuiltInsOnIsolatedRegistry() {
        let registry = DocumentFormatRegistry()
        DocumentAdaptersBootstrap.registerBuiltIns(registry: registry)
        let ids = registry.registeredFormatIds()
        #expect(ids.contains("plaintext"))
        #expect(ids.contains("csv"))
        #expect(ids.contains("tsv"))
        #expect(ids.contains("pdf"))
        #expect(ids.contains("pptx"))
        #expect(ids.contains("richdoc"))
        #expect(ids.contains("xlsx"))
    }

    @Test func canParse_acceptsRegisteredStructuredOfficeFormats() {
        DocumentAdaptersBootstrap.registerBuiltIns()

        for ext in ["xlsx", "pptx", "potx"] {
            #expect(DocumentParser.canParse(url: URL(fileURLWithPath: "/tmp/fixture.\(ext)")))
        }
    }

    /// Picker/router parity: because `canParse` sniffs arbitrary text files
    /// regardless of extension or UTI, the picker cannot use a static UTType
    /// allowlist — an empty `allowedContentTypes` array tells `NSOpenPanel` to
    /// allow all files (matching drag-and-drop's `UTType.fileURL`) and lets
    /// `attachIfAllowed` decide after selection.
    @Test func supportedDocumentTypes_allowsAllFilesInPickerForParityWithSniffing() {
        #expect(DocumentParser.supportedDocumentTypes.isEmpty)

        let extensions = [
            "md", "markdown", "txt", "toml", "ini", "cfg", "conf", "env", "log",
            "ts", "tsx", "jsx", "rs", "go", "java", "kt", "c", "cpp", "h",
            "rb", "php", "css", "scss", "sql", "lua", "tf", "dockerfile",
            "pdf", "docx", "doc", "rtf", "html", "htm",
        ]
        for ext in extensions {
            let url = URL(fileURLWithPath: "/tmp/sample.\(ext)")
            #expect(DocumentParser.canParse(url: url), "canParse must accept .\(ext)")
        }
    }

    // MARK: - Content sniffing for unknown extensions

    @Test func parseAll_attachesDrawioExtensionlessAndUnknownUtf8FilesAsDocuments() throws {
        let drawioXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <mxfile host="app.diagrams.net"><diagram name="Page-1">hello</diagram></mxfile>
            """
        let cases: [(filename: String, content: String)] = [
            ("diagram-\(UUID().uuidString).drawio", drawioXML),
            ("Makefile-\(UUID().uuidString)", "all:\n\techo hello\n"),
            ("notes-\(UUID().uuidString).unknownext", "UTF-8 text with café and 🚀\n"),
        ]

        for testCase in cases {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(testCase.filename)
            try testCase.content.write(to: url, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: url) }

            #expect(DocumentParser.canParse(url: url), "canParse must accept \(testCase.filename)")
            let attachments = try DocumentParser.parseAll(url: url)
            #expect(attachments.count == 1)
            #expect(attachments.first?.isDocument == true)
            #expect(attachments.first?.documentContent == testCase.content)
            #expect(attachments.first?.isTruncated == false)
        }
    }

    @Test func parseAll_acceptsUtf16WithBomAndRejectsNulOrUnbommedUtf16() throws {
        // UTF-16 LE with BOM
        let leURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("utf16le-\(UUID().uuidString).drawio")
        var leData = Data([0xFF, 0xFE])
        leData.append(try #require("<mxfile>LE 🚀</mxfile>".data(using: .utf16LittleEndian)))
        try leData.write(to: leURL)
        defer { try? FileManager.default.removeItem(at: leURL) }

        #expect(DocumentParser.canParse(url: leURL))
        let leAttachments = try DocumentParser.parseAll(url: leURL)
        #expect(leAttachments.first?.documentContent == "<mxfile>LE 🚀</mxfile>")

        // UTF-16 BE with BOM
        let beURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("utf16be-\(UUID().uuidString).custom")
        var beData = Data([0xFE, 0xFF])
        beData.append(try #require("Hello BE".data(using: .utf16BigEndian)))
        try beData.write(to: beURL)
        defer { try? FileManager.default.removeItem(at: beURL) }

        #expect(DocumentParser.canParse(url: beURL))
        let beAttachments = try DocumentParser.parseAll(url: beURL)
        #expect(beAttachments.first?.documentContent == "Hello BE")

        // UTF-16 LE without BOM contains NUL bytes -> rejected
        let noBomURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("utf16-nobom-\(UUID().uuidString).custom")
        try (try #require("Hello".data(using: .utf16LittleEndian))).write(to: noBomURL)
        defer { try? FileManager.default.removeItem(at: noBomURL) }
        #expect(DocumentParser.canParse(url: noBomURL) == false)

        // UTF-16 LE with BOM + embedded NUL scalar (also covers UTF-32 LE BOM FF FE 00 00) -> rejected
        let nulUtf16URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("utf16-nul-\(UUID().uuidString).custom")
        try Data([0xFF, 0xFE, 0x00, 0x00, 0x41, 0x00]).write(to: nulUtf16URL)
        defer { try? FileManager.default.removeItem(at: nulUtf16URL) }
        #expect(DocumentParser.canParse(url: nulUtf16URL) == false)
    }

    @Test func sniffTextEncoding_handlesUtf8MultiByteAcrossPrefixBoundary() throws {
        // Place a 3-byte UTF-8 character (`€` = E2 82 AC) so it straddles the 8192-byte sniff cap.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("boundary-\(UUID().uuidString).custom")
        var bytes = Data(repeating: 0x61, count: DocumentParser.sniffPrefixByteLimit - 1)
        bytes.append(contentsOf: [0xE2, 0x82, 0xAC])  // `€` split across byte 8191..8193
        bytes.append(contentsOf: " tail".utf8)
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(DocumentParser.sniffTextEncoding(url: url) == .utf8)
        #expect(DocumentParser.canParse(url: url))

        // Short file ending in truncated UTF-8 sequence (not cut by prefix cap) must be rejected.
        let invalidShort = Data([0x61, 0x62, 0xE2, 0x82])
        #expect(DocumentParser.sniffTextEncoding(prefix: invalidShort, truncatedToPrefix: false) == nil)
    }

    @Test func canParse_rejectsBinaryFilesWithUnknownOrMissingExtension() throws {
        let binaryCases: [(String, Data)] = [
            ("archive-\(UUID().uuidString).bin", Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00, 0x01, 0x07])),
            ("noext-\(UUID().uuidString)", Data([0x7F, 0x45, 0x4C, 0x46, 0x02, 0x01, 0x01, 0x00])),
            ("highbytes-\(UUID().uuidString).dat", Data([0x80, 0x81, 0xFE, 0xFF, 0xC0, 0xAF])),
        ]

        for (filename, data) in binaryCases {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
            try data.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }

            #expect(DocumentParser.canParse(url: url) == false, "binary \(filename) must be rejected")
            #expect(throws: DocumentParser.ParseError.self) {
                _ = try DocumentParser.parseAll(url: url)
            }
        }
    }

    @Test func parseAll_marksTruncatedAttachmentsAndSurfacesOnChipDetail() throws {
        let oversized = String(repeating: "x", count: DocumentParser.maxParsedTextLength + 100)
        let drawioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("huge-\(UUID().uuidString).drawio")
        try oversized.write(to: drawioURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: drawioURL) }

        let attachments = try DocumentParser.parseAll(url: drawioURL)
        let attachment = try #require(attachments.first)
        #expect(attachment.isTruncated == true)
        #expect(attachment.documentContent?.hasSuffix("character limit]") == true)
        #expect(attachment.businessDocumentSummary?.isTruncated == true)
        #expect(attachment.businessDocumentSummary?.chipDetailLabel.contains("Truncated") == true)

        // Survives Codable round-trip.
        let roundTripped = try JSONDecoder().decode(Attachment.self, from: JSONEncoder().encode(attachment))
        #expect(roundTripped.isTruncated == true)
        #expect(roundTripped.businessDocumentSummary?.chipDetailLabel.contains("Truncated") == true)
    }

    @Test func parseAll_plainTextAdapterMarksTruncatedAttachment() throws {
        DocumentAdaptersBootstrap.registerBuiltIns()
        let oversized = String(repeating: "a", count: DocumentParser.maxParsedTextLength + 50)
        let txtURL = try writeFile(content: oversized, ext: "txt")
        defer { try? FileManager.default.removeItem(at: txtURL) }

        let attachments = try DocumentParser.parseAll(url: txtURL)
        let attachment = try #require(attachments.first)
        #expect(attachment.isTruncated == true)
        #expect(attachment.businessDocumentSummary?.chipDetailLabel.contains("Truncated") == true)
    }

    // MARK: - Fixtures

    private func writeFile(content: String, ext: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-shim-\(UUID().uuidString).\(ext)")
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private struct FixtureAdapter: DocumentFormatAdapter {
        let formatId: String
        let extensions: Set<String>
        let produce: String

        func canHandle(url: URL, uti: String?) -> Bool {
            extensions.contains(url.pathExtension.lowercased())
        }

        func parse(url: URL, sizeLimit: Int64) async throws -> StructuredDocument {
            guard !produce.isEmpty else {
                throw DocumentAdapterError.emptyContent
            }
            return StructuredDocument(
                formatId: formatId,
                filename: url.lastPathComponent,
                fileSize: 0,
                representation: AnyStructuredRepresentation(
                    formatId: formatId,
                    underlying: PlainTextRepresentation(text: produce)
                ),
                textFallback: produce
            )
        }
    }

    private struct SlowFixtureAdapter: DocumentFormatAdapter {
        let formatId: String
        let extensions: Set<String>
        let sleepNanoseconds: UInt64

        func canHandle(url: URL, uti: String?) -> Bool {
            extensions.contains(url.pathExtension.lowercased())
        }

        func parse(url: URL, sizeLimit: Int64) async throws -> StructuredDocument {
            try await Task.sleep(nanoseconds: sleepNanoseconds)
            return StructuredDocument(
                formatId: formatId,
                filename: url.lastPathComponent,
                fileSize: 0,
                representation: AnyStructuredRepresentation(
                    formatId: formatId,
                    underlying: PlainTextRepresentation(text: "late")
                ),
                textFallback: "late"
            )
        }
    }
}
