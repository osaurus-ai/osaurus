//
//  BrowserStateFormatter.swift
//  OsaurusCore — Native Browser Use
//
//  Renders a `BrowserPageState` into the one page view the Browser Use
//  child reads, and builds the one-line action outcomes. Production and the
//  eval fixture world both go through here, so what a model is scored on is
//  byte-for-byte what it sees in the app.
//

import Foundation

public enum BrowserStateFormatter {
    public static let openTag = "[page]"
    public static let closeTag = "[/page]"

    /// Character budget for one page view, derived from the model's context
    /// window: about a quarter of it, at ~3.5 characters per token.
    public static func budget(forContextWindow tokens: Int) -> Int {
        let chars = Double(max(tokens, 1)) * 0.25 * 3.5
        return min(24_000, max(4_000, Int(chars)))
    }

    /// `[9] button "Send"` — how an outcome names its target.
    public static func reference(_ control: BrowserPageState.Control) -> String {
        reference(id: control.id, role: control.role, name: control.name)
    }

    public static func reference(id: Int, role: String, name: String) -> String {
        name.isEmpty ? "[\(id)] \(role)" : "[\(id)] \(role) \"\(name)\""
    }

    /// One control as a page-view line.
    public static func line(for control: BrowserPageState.Control) -> String {
        var line = (control.isNew ? "*" : "") + reference(control)
        if let value = control.value {
            line += " = \"\(value)\""
        }
        if !control.states.isEmpty {
            line += " " + control.states.joined(separator: " ")
        }
        if !control.options.isEmpty {
            line += "  options: " + control.options.joined(separator: " | ")
            if control.moreOptions > 0 { line += " | ... \(control.moreOptions) more" }
        }
        if let href = control.href, !href.isEmpty {
            line += " -> \(href)"
        }
        return line
    }

    public static func bodyLines(_ state: BrowserPageState) -> [String] {
        var lines: [String] = []
        for item in state.items {
            switch item {
            case .heading(let text): lines.append("## \(text)")
            case .text(let text): lines += wrap(text)
            case .control(let control): lines.append(line(for: control))
            case .frame(let src): lines.append("(embedded frame from \(src); its content can't be read)")
            }
        }
        if lines.isEmpty { lines.append("(the page is empty)") }
        if state.truncated { lines.append("(very long page: only the first part was read)") }
        return lines
    }

    public static func header(_ state: BrowserPageState) -> String {
        let title = state.title.isEmpty ? "(untitled)" : state.title
        return "\(openTag) \(title) | \(state.url) | screen \(state.screen) of \(max(state.screens, state.screen))"
    }

    /// The page view. `offset` continues a cut view from a character
    /// position in the body; `find` keeps only lines containing the text.
    public static func render(
        _ state: BrowserPageState,
        budget: Int,
        offset: Int = 0,
        find: String? = nil
    ) -> String {
        let lines = bodyLines(state)
        var out = [header(state)]
        if let find = find?.trimmingCharacters(in: .whitespacesAndNewlines), !find.isEmpty {
            out += findLines(lines, needle: find, budget: budget)
        } else if offset > 0 {
            out += window(lines, from: offset, budget: budget)
        } else {
            out += headAndTail(lines, budget: budget)
        }
        out.append(closeTag)
        return out.joined(separator: "\n")
    }

    /// Start offset of each line in the body joined by newlines.
    private static func offsets(_ lines: [String]) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(lines.count)
        var position = 0
        for line in lines {
            result.append(position)
            position += line.count + 1
        }
        return result
    }

    private static func headAndTail(_ lines: [String], budget: Int) -> [String] {
        let total = lines.reduce(0) { $0 + $1.count + 1 }
        guard total > budget else { return lines }
        let starts = offsets(lines)
        let headBudget = budget * 4 / 5
        let tailBudget = budget - headBudget
        var head: [String] = []
        var used = 0
        var headEnd = 0
        for (index, line) in lines.enumerated() {
            if used + line.count + 1 > headBudget, !head.isEmpty { break }
            head.append(clip(line, headBudget))
            used += line.count + 1
            headEnd = index + 1
        }
        var tail: [String] = []
        used = 0
        var tailStart = lines.count
        for index in stride(from: lines.count - 1, through: headEnd, by: -1) {
            let line = lines[index]
            if used + line.count + 1 > tailBudget { break }
            tail.insert(line, at: 0)
            used += line.count + 1
            tailStart = index
        }
        let resume = headEnd < starts.count ? starts[headEnd] : total
        let omitted = (tailStart < starts.count ? starts[tailStart] : total) - resume
        guard omitted > 0 else { return head + tail }
        return head
            + [
                "... \(omitted) characters not shown. browser_look(offset: \(resume)) continues here; "
                    + "browser_look(find: \"text\") searches the whole page ..."
            ] + tail
    }

    private static func window(_ lines: [String], from offset: Int, budget: Int) -> [String] {
        let starts = offsets(lines)
        guard let first = starts.firstIndex(where: { $0 >= offset }) else {
            return ["(offset \(offset) is past the end of the page)"]
        }
        var out: [String] = ["... continuing from offset \(starts[first]) ..."]
        var used = 0
        var next = lines.count
        for index in first ..< lines.count {
            let line = lines[index]
            if used + line.count + 1 > budget, used > 0 {
                next = index
                break
            }
            out.append(clip(line, budget))
            used += line.count + 1
        }
        if next < lines.count {
            out.append("... more below: browser_look(offset: \(starts[next])) ...")
        }
        return out
    }

    private static func findLines(_ lines: [String], needle: String, budget: Int) -> [String] {
        let lowered = needle.lowercased()
        var keep = IndexSet()
        for (index, line) in lines.enumerated() where line.lowercased().contains(lowered) {
            keep.insert(index)
            if index > 0 { keep.insert(index - 1) }
            if index + 1 < lines.count { keep.insert(index + 1) }
        }
        let matches = lines.filter { $0.lowercased().contains(lowered) }.count
        guard matches > 0 else { return ["find \"\(needle)\": no matches on this page"] }
        var out = ["find \"\(needle)\": \(matches) match\(matches == 1 ? "" : "es")"]
        var used = 0
        var previous: Int?
        for index in keep {
            if let previous, index > previous + 1 { out.append("...") }
            let line = clip(lines[index], budget)
            if used + line.count + 1 > budget {
                out.append("... more matches not shown; search for something more specific ...")
                break
            }
            out.append(line)
            used += line.count + 1
            previous = index
        }
        return out
    }

    /// Longest text line in a page view. Longer text is split so `offset`
    /// can resume inside it and `find` shows the part that matched.
    static let maxTextLine = 500

    /// Splits text at sentence ends, else spaces, into lines of at most
    /// `maxTextLine` characters.
    static func wrap(_ text: String) -> [String] {
        guard text.count > maxTextLine else { return [text] }
        var lines: [String] = []
        var rest = Substring(text)
        while rest.count > maxTextLine {
            let window = rest.prefix(maxTextLine)
            let cut =
                window.range(of: ". ", options: .backwards).map(\.upperBound)
                ?? window.lastIndex(of: " ").map { rest.index(after: $0) }
                ?? window.endIndex
            let chunk = rest[..<cut].trimmingCharacters(in: .whitespaces)
            if !chunk.isEmpty { lines.append(chunk) }
            rest = rest[cut...]
        }
        let last = rest.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { lines.append(last) }
        return lines
    }

    private static func clip(_ line: String, _ budget: Int) -> String {
        line.count > budget ? String(line.prefix(max(budget - 1, 1))) + "…" : line
    }

    // MARK: - Outcomes

    /// `[ok] click [9] button "Send" -> page changed`
    public static func success(action: String, target: String?, result: String) -> String {
        "[ok] " + ([action, target].compactMap { $0 }.joined(separator: " ")) + " -> " + result
    }

    /// `click [9] button "Send" failed: disabled. <hint>`
    public static func failure(action: String, target: String?, reason: String, hint: String? = nil) -> String {
        var line = [action, target].compactMap { $0 }.joined(separator: " ") + " failed: " + reason
        if let hint, !hint.isEmpty { line += ". " + hint }
        return line
    }

    /// A control number from the model: 3, 3.0, "3" or "[3]".
    public static func controlId(_ raw: Any?) -> Int? {
        switch raw {
        case let n as Int: return n > 0 ? n : nil
        case let d as Double where d.isFinite && d == d.rounded() && d > 0: return Int(d)
        case let s as String:
            let digits = s.trimmingCharacters(in: CharacterSet(charactersIn: "[] \n*"))
            guard let n = Int(digits), n > 0 else { return nil }
            return n
        default: return nil
        }
    }

    public static func idRequired(action: String) -> String {
        failure(
            action: action,
            target: nil,
            reason: "`id` must be a control number from the page view",
            hint: "For [3] button \"Send\" pass id 3. Call browser_look to see the numbers."
        )
    }

    /// The failure line for an id that is not on the page; the caller
    /// appends the current page view.
    public static func missingControl(action: String, id: Int) -> String {
        failure(
            action: action,
            target: "[\(id)]",
            reason: "there is no control [\(id)] on this page",
            hint: "Use a number from the current page:"
        )
    }

    public static let repeatedNoChangeHint =
        "This has changed nothing twice in a row. Try a different control, "
        + "browser_look(find: \"...\") to search the page, scroll, or finish with browser_done."

    public static func signInNote(host: String) -> String {
        "This is a sign-in page for \(host). If the goal needs the account, call "
            + "browser_ask_user(reason: \"Sign in to \(host)\"). Never type passwords yourself."
    }

    public static func humanCheckNote(host: String) -> String {
        "This page is a human check (CAPTCHA) on \(host). Proving you are a person is the user's job: call "
            + "browser_ask_user(reason: \"Complete the check on \(host)\"). Don't click it yourself."
    }

    /// What to do about an engine refusal (`disabled`, `covered`, ...).
    public static func refusalHint(
        _ reason: String,
        role: String? = nil,
        coveredBy: String? = nil,
        options: [String] = []
    ) -> String? {
        switch reason {
        case "disabled": return "Something on the page probably has to be filled in or chosen first."
        case "hidden": return "It is not visible. Open the menu or section that contains it, or scroll."
        case "outside viewport": return "Scroll to it first."
        case "covered":
            return "\(coveredBy ?? "something") is on top of it. Deal with that first, for example close or accept it."
        case "password": return "Never type passwords. Call browser_ask_user so the user can sign in."
        case "read-only", "not a text field":
            return "This control does not take typing; use browser_click or browser_select."
        case "not a select":
            return "It is a \(role ?? "control"), not a dropdown. Click it to open it, then click the option."
        case "no such option", "option disabled":
            return options.isEmpty ? nil : "The options are: " + options.joined(separator: " | ")
        case "not focusable": return "Click it first, then type."
        default: return nil
        }
    }

    /// Whether a tool result is a failed action line or refusal.
    public static func isFailure(_ result: String) -> Bool {
        let head = result.prefix(200)
        if head.hasPrefix("[ok]") { return false }
        return head.contains(" failed: ") || head.hasPrefix("[denied]") || head.hasPrefix("[blocked]")
            || ToolEnvelope.isError(result)
    }

    /// Text kept from each earlier page view in the model's history.
    public static let earlierPageTextLimit = 400

    /// Cuts the `[page] ... [/page]` block of an earlier tool result down to
    /// its text: the numbered controls go (their numbers belong to a page
    /// that is gone) and the text is capped at `limit` characters, so facts
    /// read on earlier pages stay in the history without crowding it.
    public static func condensingPageView(_ text: String, limit: Int = earlierPageTextLimit) -> String {
        guard let open = text.range(of: openTag + " "),
            let close = text.range(of: closeTag, range: open.upperBound ..< text.endIndex)
        else { return text }
        let headerEnd = text[open.lowerBound...].firstIndex(of: "\n") ?? close.lowerBound
        let title =
            text[open.upperBound ..< headerEnd].split(separator: "|").first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? "the page"
        let body = headerEnd < close.lowerBound ? text[text.index(after: headerEnd) ..< close.lowerBound] : ""
        var kept: [String] = []
        var used = 0
        for line in body.split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("[") || line.hasPrefix("*[") || line.hasPrefix("(") { continue }
            if used + line.count > limit {
                let room = limit - used
                if room > 20 { kept.append(String(line.prefix(room)) + "…") }
                kept.append("(rest of this page cut)")
                break
            }
            kept.append(line)
            used += line.count + 1
        }
        var condensed = "(earlier page \(title): text only, its controls are gone)"
        if !kept.isEmpty { condensed += "\n" + kept.joined(separator: "\n") }
        return String(text[..<open.lowerBound]) + condensed + String(text[close.upperBound...])
    }
}
