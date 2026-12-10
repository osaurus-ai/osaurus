//
//  PDFFormStateWriter.swift
//  osaurus
//
//  Writes checkbox / radio selections and /NeedAppearances into a PDF as
//  an incremental update (new versions of the touched objects appended
//  after the original bytes). PDFKit on macOS 27 regenerates the
//  appearance of any button widget it modifies as a single stream,
//  dropping the widget's named on/off states, and saves /V as a string —
//  the saved radio reads back as options "Yes", "Yes" with nothing
//  selected. Untouched widgets keep their appearance dictionaries, so the
//  editor leaves buttons alone in PDFKit and sets /AS and /V here.
//

import Foundation

enum PDFFormStateWriter {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// `states`: fully-qualified field name → on-state to select, or nil
    /// to turn every widget of the field off.
    static func update(_ data: Data, states: [String: String?], needAppearances: Bool) throws -> Data {
        let file = try PDFObjectFile(data)
        var replaced: [Int: (generation: Int, value: PDFValue)] = [:]
        func current(_ number: Int) -> PDFValue? { replaced[number]?.value ?? file.object(number)?.value }
        func set(_ number: Int, _ key: String, _ value: PDFValue) {
            guard case .dict(var entries)? = current(number), let generation = file.object(number)?.generation,
                entries.value(key) != value
            else { return }
            entries.set(key, value)
            replaced[number] = (generation, .dict(entries))
        }

        if !states.isEmpty {
            var found: Set<String> = []
            for number in file.objectNumbers {
                guard case .dict(let widget)? = file.object(number)?.value,
                    widget.value("Subtype") == .name("Widget"),
                    let field = file.fieldName(ofWidget: number),
                    let wanted = states[field.name]
                else { continue }
                found.insert(field.name)
                let onStates = file.appearanceStates(of: widget).filter { $0 != "Off" }
                let selected = wanted.flatMap { onStates.isEmpty || onStates.contains($0) ? $0 : nil }
                set(number, "AS", .name(selected ?? "Off"))
                set(field.object, "V", .name(wanted ?? "Off"))
            }
            if let missing = states.keys.sorted().first(where: { !found.contains($0) }) {
                throw Failure(description: "the saved PDF has no widget for field \"\(missing)\"")
            }
        }

        if needAppearances, case .ref(let root, _)? = file.trailer.value("Root"), case .dict(let catalog)? = current(root) {
            switch catalog.value("AcroForm") {
            case .ref(let form, _)?:
                set(form, "NeedAppearances", .raw("true"))
            case .dict(var form)?:
                form.set("NeedAppearances", .raw("true"))
                set(root, "AcroForm", .dict(form))
            default:
                break
            }
        }

        guard !replaced.isEmpty else { return data }
        var out = data
        if out.last != UInt8(ascii: "\n") { out.append(UInt8(ascii: "\n")) }
        var offsets: [(number: Int, generation: Int, offset: Int)] = []
        for number in replaced.keys.sorted() {
            let (generation, value) = replaced[number]!
            offsets.append((number, generation, out.count))
            out.append(Data("\(number) \(generation) obj\n".utf8))
            out.append(value.serialized)
            out.append(Data("\nendobj\n".utf8))
        }
        let xrefOffset = out.count
        var xref = "xref\n"
        for entry in offsets {
            xref += "\(entry.number) 1\n"
            xref += String(format: "%010d %05d n \n", entry.offset, entry.generation)
        }
        var trailer = file.trailer
        trailer.set("Prev", .raw(String(file.startXref)))
        trailer.remove("XRefStm")
        out.append(Data(xref.utf8))
        out.append(Data("trailer\n".utf8))
        out.append(PDFValue.dict(trailer).serialized)
        out.append(Data("\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return out
    }
}

// MARK: - Object model

/// Just enough of the PDF object syntax to read dictionaries and write
/// them back: strings and numbers keep their original bytes.
indirect enum PDFValue: Equatable {
    case name(String)
    case string(Data)
    case ref(Int, Int)
    case array([PDFValue])
    case dict(PDFDict)
    case raw(String)

    func dictValue(_ key: String) -> PDFValue? {
        if case .dict(let dict) = self { return dict.value(key) }
        return nil
    }

    var serialized: Data {
        switch self {
        case .name(let name): return Data(PDFValue.encodeName(name).utf8)
        case .string(let raw): return raw
        case .ref(let number, let generation): return Data("\(number) \(generation) R".utf8)
        case .raw(let token): return Data(token.utf8)
        case .array(let items):
            var out = Data("[".utf8)
            for item in items {
                out.append(UInt8(ascii: " "))
                out.append(item.serialized)
            }
            out.append(Data(" ]".utf8))
            return out
        case .dict(let dict):
            var out = Data("<<".utf8)
            for (key, value) in dict.entries {
                out.append(Data(" \(PDFValue.encodeName(key)) ".utf8))
                out.append(value.serialized)
            }
            out.append(Data(" >>".utf8))
            return out
        }
    }

    static func encodeName(_ name: String) -> String {
        var out = "/"
        for byte in name.utf8 {
            let char = Character(Unicode.Scalar(byte))
            if byte > 0x20, byte < 0x7F, !"()<>[]{}/%#".contains(char) {
                out.append(char)
            } else {
                out += String(format: "#%02X", byte)
            }
        }
        return out
    }

    /// Text of a PDF string (literal or hex), UTF-16BE when it carries a
    /// byte-order mark, PDFDocEncoding (≈ Latin-1) otherwise.
    var text: String? {
        guard case .string(let raw) = self, let first = raw.first else { return nil }
        let body = Array(raw.dropFirst().dropLast())
        var bytes: [UInt8] = []
        if first == UInt8(ascii: "<") {
            let hex = body.filter { !PDFLexer.isWhitespace($0) }
            var index = 0
            while index < hex.count {
                let pair = String(bytes: hex[index..<min(index + 2, hex.count)], encoding: .ascii) ?? ""
                bytes.append(UInt8(pair.count == 1 ? pair + "0" : pair, radix: 16) ?? 0)
                index += 2
            }
        } else {
            var index = 0
            while index < body.count {
                var byte = body[index]
                index += 1
                if byte == UInt8(ascii: "\\"), index < body.count {
                    let next = body[index]
                    index += 1
                    switch next {
                    case UInt8(ascii: "n"): byte = 0x0A
                    case UInt8(ascii: "r"): byte = 0x0D
                    case UInt8(ascii: "t"): byte = 0x09
                    case UInt8(ascii: "b"): byte = 0x08
                    case UInt8(ascii: "f"): byte = 0x0C
                    case UInt8(ascii: "0")...UInt8(ascii: "7"):
                        var value = Int(next - UInt8(ascii: "0"))
                        for _ in 0..<2 where index < body.count && (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(body[index]) {
                            value = value * 8 + Int(body[index] - UInt8(ascii: "0"))
                            index += 1
                        }
                        byte = UInt8(value & 0xFF)
                    case 0x0A, 0x0D:
                        if next == 0x0D, index < body.count, body[index] == 0x0A { index += 1 }
                        continue
                    default: byte = next
                    }
                }
                bytes.append(byte)
            }
        }
        if bytes.starts(with: [0xFE, 0xFF]) {
            return String(bytes: bytes.dropFirst(2), encoding: .utf16BigEndian)
        }
        return String(bytes: bytes, encoding: .isoLatin1)
    }
}

struct PDFDict: Equatable {
    var entries: [(String, PDFValue)]

    func value(_ key: String) -> PDFValue? { entries.first { $0.0 == key }?.1 }

    mutating func set(_ key: String, _ value: PDFValue) {
        if let index = entries.firstIndex(where: { $0.0 == key }) {
            entries[index].1 = value
        } else {
            entries.append((key, value))
        }
    }

    mutating func remove(_ key: String) { entries.removeAll { $0.0 == key } }

    static func == (lhs: PDFDict, rhs: PDFDict) -> Bool {
        lhs.entries.count == rhs.entries.count && zip(lhs.entries, rhs.entries).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }
}

// MARK: - File

/// A classic cross-reference-table PDF (what PDFKit writes): object
/// offsets from every xref section, newest first, and the latest trailer.
struct PDFObjectFile {
    let bytes: [UInt8]
    let startXref: Int
    private(set) var trailer = PDFDict(entries: [])
    private var offsets: [Int: Int] = [:]

    init(_ data: Data) throws {
        bytes = [UInt8](data)
        guard let marker = PDFObjectFile.lastRange(of: Array("startxref".utf8), in: bytes) else {
            throw PDFFormStateWriter.Failure(description: "the saved PDF has no startxref")
        }
        var lexer = PDFLexer(bytes: bytes, index: marker + 9)
        guard case .raw(let token)? = lexer.next(), let start = Int(token) else {
            throw PDFFormStateWriter.Failure(description: "the saved PDF's startxref is unreadable")
        }
        startXref = start
        var section: Int? = start
        var visited: Set<Int> = []
        while let position = section, visited.insert(position).inserted {
            var lexer = PDFLexer(bytes: bytes, index: position)
            guard case .raw("xref")? = lexer.next() else {
                throw PDFFormStateWriter.Failure(description: "the saved PDF uses a cross-reference stream")
            }
            while case .raw(let first)? = lexer.peek(), let firstNumber = Int(first) {
                _ = lexer.next()
                guard case .raw(let countToken)? = lexer.next(), let count = Int(countToken) else { break }
                for number in firstNumber..<(firstNumber + count) {
                    guard case .raw(let offset)? = lexer.next(), case .raw = lexer.next(), case .raw(let kind)? = lexer.next()
                    else { break }
                    if kind == "n", offsets[number] == nil, let value = Int(offset) { offsets[number] = value }
                }
            }
            guard case .raw("trailer")? = lexer.next(), case .dict(let dict)? = lexer.next() else {
                throw PDFFormStateWriter.Failure(description: "the saved PDF has no trailer")
            }
            if trailer.entries.isEmpty { trailer = dict }
            if case .raw(let prev)? = dict.value("Prev") { section = Int(prev) } else { section = nil }
        }
    }

    var objectNumbers: [Int] { offsets.keys.sorted() }

    func object(_ number: Int) -> (generation: Int, value: PDFValue)? {
        parsedObject(number).map { ($0.generation, $0.value) }
    }

    /// State names of a button widget's normal appearance (`/AP /N`).
    /// Either level can be an indirect object (PDFKit on macOS 26 writes
    /// `/AP n 0 R`); a single appearance stream has no named states.
    func appearanceStates(of widget: PDFDict) -> [String] {
        guard case .dict(let appearance)? = resolved(widget.value("AP")),
            case .dict(let normal)? = resolved(appearance.value("N"))
        else { return [] }
        return normal.entries.map(\.0)
    }

    /// `value`, or the dictionary it refers to. Nil for a stream: its
    /// dictionary describes the stream, it isn't the referenced value.
    private func resolved(_ value: PDFValue?) -> PDFValue? {
        guard case .ref(let number, _)? = value else { return value }
        guard let object = parsedObject(number), !object.isStream else { return nil }
        return object.value
    }

    private func parsedObject(_ number: Int) -> (generation: Int, value: PDFValue, isStream: Bool)? {
        guard let offset = offsets[number], offset < bytes.count else { return nil }
        var lexer = PDFLexer(bytes: bytes, index: offset)
        guard case .raw(let numberToken)? = lexer.next(), Int(numberToken) == number,
            case .raw(let generationToken)? = lexer.next(), let generation = Int(generationToken),
            case .raw("obj")? = lexer.next(), let value = lexer.next()
        else { return nil }
        return (generation, value, lexer.peek() == .raw("stream"))
    }

    /// Fully-qualified name (`/T` parts joined with ".") and the object
    /// number of the terminal field the widget belongs to.
    func fieldName(ofWidget number: Int) -> (name: String, object: Int)? {
        var parts: [String] = []
        var field: Int?
        var node = number
        var visited: Set<Int> = []
        while visited.insert(node).inserted, case .dict(let dict)? = object(node)?.value {
            if let part = dict.value("T")?.text {
                parts.insert(part, at: 0)
                if field == nil { field = node }
            }
            guard case .ref(let parent, _)? = dict.value("Parent") else { break }
            node = parent
        }
        guard let field, !parts.isEmpty else { return nil }
        return (parts.joined(separator: "."), field)
    }

    private static func lastRange(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard haystack.count >= needle.count else { return nil }
        var index = haystack.count - needle.count
        while index >= 0 {
            if haystack[index] == needle[0], Array(haystack[index..<(index + needle.count)]) == needle { return index }
            index -= 1
        }
        return nil
    }
}

// MARK: - Lexer

struct PDFLexer {
    let bytes: [UInt8]
    var index: Int

    static func isWhitespace(_ byte: UInt8) -> Bool { [0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20].contains(byte) }
    static func isDelimiter(_ byte: UInt8) -> Bool { Array("()<>[]{}/%".utf8).contains(byte) }

    mutating func peek() -> PDFValue? {
        var copy = self
        return copy.next()
    }

    /// The next value; `N G R` collapses to `.ref`, and keywords
    /// (`obj`, `xref`, `trailer`, numbers, booleans) come back `.raw`.
    mutating func next() -> PDFValue? {
        skipSpace()
        guard index < bytes.count else { return nil }
        let byte = bytes[index]
        switch byte {
        case UInt8(ascii: "/"):
            index += 1
            var name: [UInt8] = []
            while index < bytes.count, !Self.isWhitespace(bytes[index]), !Self.isDelimiter(bytes[index]) {
                if bytes[index] == UInt8(ascii: "#"), index + 2 < bytes.count,
                    let decoded = UInt8(String(decoding: bytes[(index + 1)...(index + 2)], as: UTF8.self), radix: 16)
                {
                    name.append(decoded)
                    index += 3
                } else {
                    name.append(bytes[index])
                    index += 1
                }
            }
            return .name(String(decoding: name, as: UTF8.self))
        case UInt8(ascii: "("):
            let start = index
            var depth = 0
            while index < bytes.count {
                let current = bytes[index]
                index += 1
                if current == UInt8(ascii: "\\") {
                    index += 1
                } else if current == UInt8(ascii: "(") {
                    depth += 1
                } else if current == UInt8(ascii: ")") {
                    depth -= 1
                    if depth == 0 { break }
                }
            }
            return .string(Data(bytes[start..<min(index, bytes.count)]))
        case UInt8(ascii: "<"):
            if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "<") {
                index += 2
                var entries: [(String, PDFValue)] = []
                while true {
                    skipSpace()
                    guard index < bytes.count else { break }
                    if bytes[index] == UInt8(ascii: ">") {
                        index += 2
                        break
                    }
                    guard case .name(let key)? = next(), let value = next() else { break }
                    entries.append((key, value))
                }
                return .dict(PDFDict(entries: entries))
            }
            let start = index
            while index < bytes.count, bytes[index] != UInt8(ascii: ">") { index += 1 }
            index += 1
            return .string(Data(bytes[start..<min(index, bytes.count)]))
        case UInt8(ascii: "["):
            index += 1
            var items: [PDFValue] = []
            while true {
                skipSpace()
                guard index < bytes.count else { break }
                if bytes[index] == UInt8(ascii: "]") {
                    index += 1
                    break
                }
                guard let item = next() else { break }
                items.append(item)
            }
            return .array(items)
        default:
            let token = readToken()
            guard Int(token) != nil else { return .raw(token) }
            var lookahead = self
            if case .raw(let generation)? = lookahead.nextToken(), Int(generation) != nil,
                case .raw("R")? = lookahead.nextToken(), let number = Int(token), let gen = Int(generation)
            {
                self = lookahead
                return .ref(number, gen)
            }
            return .raw(token)
        }
    }

    private mutating func nextToken() -> PDFValue? {
        skipSpace()
        guard index < bytes.count, !Self.isDelimiter(bytes[index]) else { return nil }
        return .raw(readToken())
    }

    private mutating func readToken() -> String {
        let start = index
        while index < bytes.count, !Self.isWhitespace(bytes[index]), !Self.isDelimiter(bytes[index]) { index += 1 }
        if index == start { index += 1 }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func skipSpace() {
        while index < bytes.count {
            if Self.isWhitespace(bytes[index]) {
                index += 1
            } else if bytes[index] == UInt8(ascii: "%") {
                while index < bytes.count, bytes[index] != 0x0A, bytes[index] != 0x0D { index += 1 }
            } else {
                return
            }
        }
    }
}
