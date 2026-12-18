//
//  DocumentParser.swift
//  osaurus
//
//  Parses document files into plain text for context injection.
//  Uses macOS built-in frameworks (PDFKit, NSAttributedString) — no external dependencies.
//

import AppKit
import Foundation
import PDFKit
import UniformTypeIdentifiers

enum DocumentParser {

    static let maxParsedTextLength = 500_000  // ~500KB of text

    /// Bounded prefix length read when sniffing whether a file with an unknown
    /// extension contains plain text.
    static let sniffPrefixByteLimit = 8_192

    /// Hard byte cap applied before the file is read into memory. The post-read
    /// `maxParsedTextLength` trim only bounds the *decoded* text, so a crafted
    /// latin-1 or rich-document input could still balloon RAM during decode.
    /// Matches the image cap in `FloatingInputCard`.
    static let maxFileSize = 10 * 1024 * 1024
    private static let registryAdapterTimeout = UnfairLockedBox<TimeInterval>(15)

    enum SniffedTextEncoding: Equatable {
        case utf8
        case utf16LittleEndian
        case utf16BigEndian
    }

    enum ParseError: LocalizedError {
        case unsupportedFormat(String)
        case readFailed(String)
        case fileTooLarge
        case emptyContent

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat(let ext): return "Unsupported file format: .\(ext)"
            case .readFailed(let reason): return "Failed to read file: \(reason)"
            case .fileTooLarge: return "Document is too large to attach"
            case .emptyContent: return "Document appears to be empty"
            }
        }
    }

    // MARK: - Public API

    static func withRegistryAdapterTimeoutForTesting<T>(
        _ timeout: TimeInterval,
        _ body: () throws -> T
    ) rethrows -> T {
        let previous = registryAdapterTimeout.get()
        registryAdapterTimeout.set(timeout)
        defer { registryAdapterTimeout.set(previous) }
        return try body()
    }

    static func parse(url: URL) throws -> Attachment {
        let results = try parseAll(url: url)
        guard let first = results.first else {
            throw ParseError.emptyContent
        }
        return first
    }

    /// Parse a file into one or more attachments.
    /// PDFs with no extractable text are rendered as page images (one per page).
    static func parseAll(url: URL) throws -> [Attachment] {
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if fileSize > maxFileSize {
            throw ParseError.fileTooLarge
        }
        let ext = url.pathExtension.lowercased()
        let filename = url.lastPathComponent

        // Registry-routed path. Falls through when no adapter claims the file
        // OR when the claiming adapter surfaces `.emptyContent` /
        // `.unsupportedFormat`, so the legacy switch below still handles
        // e.g. image-only PDFs and any format an adapter hasn't taken over.
        let adapterClaimed: Bool
        switch try routeThroughRegistry(url: url, fileSize: fileSize) {
        case .handled(let attachments):
            return attachments
        case .adapterDeclined:
            adapterClaimed = true
        case .noAdapter:
            adapterClaimed = false
        }

        // PDF may fall back to image rendering if text extraction yields nothing
        if ext == "pdf" {
            return try parsePDFWithFallback(url: url, filename: filename, fileSize: fileSize)
        }

        let content: String
        switch ext {
        case _ where isPlainText(ext: ext):
            content = try parsePlainText(url: url)
        case "docx":
            content = try parseRichDocument(url: url)
        case "doc":
            content = try parseRichDocument(url: url, type: .docFormat)
        case "rtf", "rtfd":
            content = try parseRichDocument(url: url, type: .rtf)
        case "html", "htm":
            content = try parseRichDocument(url: url, type: .html)
        default:
            guard !adapterClaimed, sniffTextEncoding(url: url) != nil else {
                throw ParseError.unsupportedFormat(ext)
            }
            content = try parsePlainText(url: url)
        }

        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ParseError.emptyContent
        }

        let (trimmed, isTruncated) = truncateIfNeeded(content)

        return [.document(filename: filename, content: trimmed, fileSize: fileSize, isTruncated: isTruncated)]
    }

    static func truncateIfNeeded(_ content: String) -> (text: String, isTruncated: Bool) {
        guard content.count > maxParsedTextLength else {
            return (content, false)
        }
        let trimmed =
            String(content.prefix(maxParsedTextLength))
            + "\n\n[Document truncated — exceeded \(maxParsedTextLength) character limit]"
        return (trimmed, true)
    }

    static func canParse(url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if isPlainText(ext: ext) || richDocumentExtensions.contains(ext) {
            return true
        }

        let uti = UTType(filenameExtension: ext)?.identifier
        if DocumentFormatRegistry.shared.adapter(for: url, uti: uti) != nil {
            return true
        }

        return sniffTextEncoding(url: url) != nil
    }

    static func isImageFile(url: URL) -> Bool {
        guard let utType = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return utType.conforms(to: .image)
    }

    /// UTTypes for the file picker's `allowedContentTypes`. Must stay in
    /// parity with `canParse(url:)`. Because `canParse(url:)` accepts any
    /// text file via content sniffing regardless of extension or UTI, that set
    /// cannot be expressed as a `UTType` list — an empty list tells
    /// `NSOpenPanel` to allow all files and lets `attachIfAllowed` decide.
    static var supportedDocumentTypes: [UTType] {
        []
    }

    // MARK: - Plain Text

    private static let plainTextExtensions: Set<String> = [
        "txt", "md", "markdown", "csv", "tsv",
        "json", "xml", "yaml", "yml", "toml",
        "log", "ini", "cfg", "conf", "env",
        "swift", "py", "js", "ts", "tsx", "jsx",
        "rs", "go", "java", "kt", "c", "cpp", "h", "hpp",
        "rb", "php", "sh", "bash", "zsh", "fish",
        "css", "scss", "less", "sql",
        "r", "m", "mm", "lua", "pl", "ex", "exs",
        "zig", "nim", "dart", "scala", "groovy",
        "tf", "hcl", "dockerfile",
        "gitignore", "editorconfig", "prettierrc",
    ]

    private static let richDocumentExtensions: Set<String> = [
        "pdf", "docx", "doc", "rtf", "rtfd", "html", "htm",
    ]

    private static func isPlainText(ext: String) -> Bool {
        plainTextExtensions.contains(ext)
    }

    /// Whether `ext` is one of the extensions decoded as raw plain text
    /// (source code, CSV/TSV, JSON, config, etc.). Exposed so callers
    /// like `file_read` can keep the raw line-numbered read path for
    /// these — preserving `start_line`/`end_line` semantics — and only
    /// route the binary-but-text-extractable formats (pdf/docx/pptx/...)
    /// through the parser.
    static func isPlainTextExtension(_ ext: String) -> Bool {
        isPlainText(ext: ext.lowercased())
    }

    /// Sniff a bounded prefix of `url` to decide whether a file with an
    /// unknown extension is plain text (UTF-8 or UTF-16 with a BOM, no NULs).
    static func sniffTextEncoding(url: URL) -> SniffedTextEncoding? {
        guard url.isFileURL else { return nil }
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey]),
            values.isRegularFile == true
        else { return nil }

        guard let handle = try? FileHandle(forReadingFrom: resolved) else { return nil }
        defer { try? handle.close() }

        let raw: Data
        do {
            raw = try handle.read(upToCount: sniffPrefixByteLimit + 1) ?? Data()
        } catch {
            return nil
        }

        let truncatedToPrefix = raw.count > sniffPrefixByteLimit
        let prefix = truncatedToPrefix ? Data(raw.prefix(sniffPrefixByteLimit)) : raw
        return sniffTextEncoding(prefix: prefix, truncatedToPrefix: truncatedToPrefix)
    }

    static func sniffTextEncoding(prefix: Data, truncatedToPrefix: Bool) -> SniffedTextEncoding? {
        if prefix.count >= 2 {
            let b0 = prefix[prefix.startIndex]
            let b1 = prefix[prefix.index(after: prefix.startIndex)]
            if b0 == 0xFF && b1 == 0xFE {
                return isValidUTF16Payload(
                    prefix.dropFirst(2),
                    littleEndian: true,
                    truncatedToPrefix: truncatedToPrefix
                ) ? .utf16LittleEndian : nil
            }
            if b0 == 0xFE && b1 == 0xFF {
                return isValidUTF16Payload(
                    prefix.dropFirst(2),
                    littleEndian: false,
                    truncatedToPrefix: truncatedToPrefix
                ) ? .utf16BigEndian : nil
            }
        }

        if prefix.contains(0x00) {
            return nil
        }

        let candidate = truncatedToPrefix ? trimmingIncompleteTrailingUTF8Sequence(prefix) : prefix
        return String(bytes: candidate, encoding: .utf8) != nil ? .utf8 : nil
    }

    private static func isValidUTF16Payload(
        _ payload: Data.SubSequence,
        littleEndian: Bool,
        truncatedToPrefix: Bool
    ) -> Bool {
        var byteCount = payload.count
        if byteCount % 2 != 0 {
            guard truncatedToPrefix else { return false }
            byteCount -= 1
        }
        let unitCount = byteCount / 2
        if unitCount == 0 { return true }

        var units: [UInt16] = []
        units.reserveCapacity(unitCount)
        let base = payload.startIndex
        for i in 0 ..< unitCount {
            let lo = payload[base + i * 2]
            let hi = payload[base + i * 2 + 1]
            let unit: UInt16 =
                littleEndian
                ? UInt16(lo) | (UInt16(hi) << 8)
                : (UInt16(lo) << 8) | UInt16(hi)
            if unit == 0x0000 {
                // Reject NUL scalars (also rejects UTF-32 LE BOM FF FE 00 00).
                return false
            }
            units.append(unit)
        }

        var endIndex = units.count
        if truncatedToPrefix, let last = units.last, (0xD800 ... 0xDBFF).contains(last) {
            endIndex -= 1
        }

        var index = 0
        while index < endIndex {
            let unit = units[index]
            if (0xD800 ... 0xDBFF).contains(unit) {
                guard index + 1 < endIndex,
                    (0xDC00 ... 0xDFFF).contains(units[index + 1])
                else { return false }
                index += 2
            } else if (0xDC00 ... 0xDFFF).contains(unit) {
                return false
            } else {
                index += 1
            }
        }
        return true
    }

    private static func trimmingIncompleteTrailingUTF8Sequence(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        let bytes = Array(data)
        let count = bytes.count

        var continuationCount = 0
        while continuationCount < min(3, count),
            (bytes[count - 1 - continuationCount] & 0xC0) == 0x80
        {
            continuationCount += 1
        }

        let leadIndex = count - 1 - continuationCount
        guard leadIndex >= 0 else { return data }
        let lead = bytes[leadIndex]

        let expectedLength: Int?
        switch lead {
        case 0xC2 ... 0xDF: expectedLength = 2
        case 0xE0 ... 0xEF: expectedLength = 3
        case 0xF0 ... 0xF4: expectedLength = 4
        default: expectedLength = nil
        }

        guard let expectedLength else { return data }
        if continuationCount + 1 < expectedLength {
            return Data(bytes[..<leadIndex])
        }
        return data
    }

    static func decodePlainText(_ data: Data) -> String? {
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(after: data.startIndex)]
            if b0 == 0xFF && b1 == 0xFE {
                return String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
            }
            if b0 == 0xFE && b1 == 0xFF {
                return String(data: data.dropFirst(2), encoding: .utf16BigEndian)
            }
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .isoLatin1)
    }

    private static func parsePlainText(url: URL) throws -> String {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ParseError.readFailed(error.localizedDescription)
        }
        if let decoded = decodePlainText(data) {
            return decoded
        }
        throw ParseError.readFailed("Could not decode text file")
    }

    // MARK: - PDF

    /// Maximum number of PDF pages to render as images when text extraction fails
    private static let maxPDFImagePages = 20

    private static func parsePDFWithFallback(url: URL, filename: String, fileSize: Int) throws -> [Attachment] {
        guard let document = PDFDocument(url: url) else {
            throw ParseError.readFailed("Could not open PDF")
        }

        // Try text extraction first
        let text = extractPDFText(from: document)
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let (trimmed, isTruncated) = truncateIfNeeded(text)
            return [.document(filename: filename, content: trimmed, fileSize: fileSize, isTruncated: isTruncated)]
        }

        // Text extraction yielded nothing — render pages as images
        let images = renderPDFPagesAsImages(document: document, maxPages: maxPDFImagePages)
        guard !images.isEmpty else {
            throw ParseError.emptyContent
        }

        return images.map { .image($0) }
    }

    private static func extractPDFText(from document: PDFDocument) -> String {
        var pages: [String] = []
        for i in 0 ..< document.pageCount {
            if let page = document.page(at: i), let text = page.string {
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    pages.append(text)
                }
            }
        }
        return pages.joined(separator: "\n\n")
    }

    private static let maxPixelsPerPage = 4000 * 4000  // ~16MP cap per page

    private static func renderPDFPagesAsImages(document: PDFDocument, maxPages: Int) -> [Data] {
        let pageCount = min(document.pageCount, maxPages)
        var images: [Data] = []
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        for i in 0 ..< pageCount {
            guard let page = document.page(at: i) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            // Render at 2x for readability
            let scale: CGFloat = 2.0
            let intWidth = Int(bounds.width * scale)
            let intHeight = Int(bounds.height * scale)

            guard intWidth > 0, intHeight > 0, intWidth <= maxPixelsPerPage / intHeight else { continue }

            guard
                let context = CGContext(
                    data: nil,
                    width: intWidth,
                    height: intHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                )
            else { continue }

            // White background
            context.setFillColor(CGColor.white)
            context.fill(CGRect(x: 0, y: 0, width: intWidth, height: intHeight))

            context.scaleBy(x: scale, y: scale)
            page.draw(with: .mediaBox, to: context)

            guard let cgImage = context.makeImage() else { continue }
            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: bounds.width, height: bounds.height))
            if let pngData = nsImage.pngData() {
                images.append(pngData)
            }
        }
        return images
    }

    // MARK: - Rich Documents (DOCX, RTF, HTML)

    private static func parseRichDocument(url: URL, type: NSAttributedString.DocumentType? = nil) throws -> String {
        do {
            var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [:]
            if let type = type {
                options[.documentType] = type
            }
            let attributed = try NSAttributedString(
                url: url,
                options: options,
                documentAttributes: nil
            )
            return attributed.string
        } catch {
            throw ParseError.readFailed(error.localizedDescription)
        }
    }

    // MARK: - Registry shim

    private enum RegistryRouteOutcome {
        case handled([Attachment])
        case adapterDeclined
        case noAdapter
    }

    /// Tries the document format registry before the legacy switch. The
    /// registry runs async; we block on a dedicated dispatch queue so the
    /// synchronous `parseAll` contract is preserved during the migration
    /// window. Once every caller is async (stage-4 PR 10), this shim goes
    /// away.
    ///
    /// Return value conventions:
    /// - `.noAdapter` — no adapter is registered; legacy path handles it.
    /// - `.adapterDeclined` — a claiming adapter declined via `.emptyContent` /
    ///   `.unsupportedFormat`; legacy known-extension handlers (e.g. image-only
    ///   PDFs) still get a shot, without falling back to unknown-extension sniffing.
    /// - `.handled` — the adapter produced a text view; convert to `[Attachment]`.
    /// - throws — adapter produced a non-recoverable error (size / read /
    ///   write); surface as `ParseError`.
    private static func routeThroughRegistry(url: URL, fileSize: Int) throws -> RegistryRouteOutcome {
        let registry = DocumentFormatRegistry.shared
        guard let adapter = registry.adapter(for: url) else { return .noAdapter }

        let sizeLimit = DocumentLimits.limit(forFormatId: adapter.formatId)
        do {
            let document = try runBlocking {
                try await adapter.parse(url: url, sizeLimit: sizeLimit)
            }
            return .handled([.structuredDocument(document)])
        } catch DocumentAdapterError.emptyContent, DocumentAdapterError.unsupportedFormat {
            // Fall through so the legacy switch (image-only PDFs, formats
            // without an adapter yet) still gets a shot.
            return .adapterDeclined
        } catch DocumentAdapterError.sizeLimitExceeded {
            throw ParseError.fileTooLarge
        } catch let DocumentAdapterError.readFailed(reason) {
            throw ParseError.readFailed(reason)
        } catch DocumentAdapterError.writeFailed, DocumentAdapterError.cancelled {
            throw ParseError.readFailed("Adapter emitted non-read error for ingress")
        } catch BlockingAwaitError.timedOut(let timeout) {
            throw ParseError.readFailed("Document adapter timed out after \(formatTimeout(timeout)) seconds")
        } catch {
            throw ParseError.readFailed(error.localizedDescription)
        }
    }

    /// Synchronously awaits an async body. The shim is called from
    /// `parseAll` which is itself invoked from UI callbacks that are still
    /// synchronous — see `FloatingInputCard`. Dropping the semaphore means
    /// reworking every ingress call site, which isn't in scope for PR 3.
    private static func runBlocking<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = UnfairLockedBox<Result<T, Error>?>(nil)

        let task = Task.detached {
            let result: Result<T, Error>
            do {
                result = .success(try await body())
            } catch {
                result = .failure(error)
            }
            resultBox.set(result)
            semaphore.signal()
        }

        let waitResult = semaphore.wait(timeout: deadline(after: registryAdapterTimeout.get()))
        guard waitResult == .success else {
            // Adapter implementations are extension points. A hung adapter
            // should lose its ingest attempt, not wedge the synchronous UI
            // bridge that is still in place while parser callers migrate.
            task.cancel()
            throw BlockingAwaitError.timedOut(registryAdapterTimeout.get())
        }

        guard let result = resultBox.get() else {
            throw BlockingAwaitError.missingResult
        }
        switch result {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }

    private static func deadline(after timeout: TimeInterval) -> DispatchTime {
        guard timeout.isFinite, timeout > 0 else { return .now() }
        let milliseconds = max(1, Int((min(timeout, 86_400) * 1_000).rounded(.up)))
        return .now() + .milliseconds(milliseconds)
    }

    private static func formatTimeout(_ timeout: TimeInterval) -> String {
        timeout.rounded() == timeout
            ? String(Int(timeout))
            : String(format: "%.2f", timeout)
    }

    private enum BlockingAwaitError: Error {
        case timedOut(TimeInterval)
        case missingResult
    }
}

/// Tiny lock-box so the blocking-await shim above can hand a value back
/// across the actor/thread boundary without tripping Swift 6 sendability.
private final class UnfairLockedBox<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: Value) { lock.lock(); defer { lock.unlock() }; value = newValue }
}
