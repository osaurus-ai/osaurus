//
//  ImageInputSchemeRejectionTests.swift
//  osaurusTests
//
//  Security regression: HTTPHandler.decodeImageInput is the local image
//  engine's input decoder for POST /images/edits and POST /images/upscale.
//  It must never read a caller-supplied file:// path or fetch an http(s)://
//  URL — otherwise a paired inference peer (Model Sharing enabled) can
//  exfiltrate the owner's local image files. This mirrors the guard already
//  present in decodeImageInputWithMIME. Place under Tests/Networking/.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Image input scheme rejection")
struct ImageInputSchemeRejectionTests {

    @Test("file:// source is rejected even when the file exists and decodes")
    func rejectsFileScheme() throws {
        let onDisk = FileManager.default.temporaryDirectory
            .appendingPathComponent("regress-\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: onDisk)
        defer { try? FileManager.default.removeItem(at: onDisk) }

        #expect(HTTPHandler.decodeImageInput("file://\(onDisk.path)") == nil)
        #expect(HTTPHandler.decodeImageInput(onDisk.absoluteString) == nil)
    }

    @Test("http(s):// source is rejected (no remote fetch / SSRF)")
    func rejectsRemoteSchemes() {
        #expect(HTTPHandler.decodeImageInput("http://169.254.169.254/latest/meta-data/") == nil)
        #expect(HTTPHandler.decodeImageInput("https://example.com/a.png") == nil)
    }

    @Test("data: URIs and bare base64 still decode")
    func acceptsInlineData() {
        let pngMagic = Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()
        #expect(HTTPHandler.decodeImageInput("data:image/png;base64,\(pngMagic)") != nil)
        #expect(HTTPHandler.decodeImageInput(pngMagic) != nil)
    }
}
