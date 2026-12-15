//
//  BrowserStepLabel.swift
//  OsaurusCore — Native Browser Use
//
//  The plain-language step names the chat card, the step log and the
//  preview window show ("Typing “Ada Lovelace” into Name"), and the short
//  outcome after each step. Built from the tool call and the control it
//  targets, never from the model's own narration.
//

import Foundation

enum BrowserStepLabel {
    /// The control a step acts on, as the page names it.
    struct Target: Equatable {
        let role: String
        let name: String
    }

    static let maxQuoted = 40

    static func describe(tool: String, args: [String: Any], target: Target?) -> String {
        let id = BrowserStateFormatter.controlId(args["id"])
        switch tool {
        case "browser_navigate":
            let url = (args["url"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let host = URL(string: url.contains("://") ? url : "https://" + url)?.host
            return L("Opening \(host ?? quoted(url))")
        case "browser_look":
            if let find = nonEmpty(args["find"]) { return L("Looking for “\(quoted(find))” on the page") }
            if let offset = args["offset"], BrowserStateFormatter.controlId(offset) ?? 0 > 0 {
                return L("Reading further down the page")
            }
            return L("Reading the page")
        case "browser_click":
            let name = targetName(target, id: id)
            switch target?.role {
            case "link": return L("Opening the link \(name)")
            case "checkbox", "switch", "radio": return L("Ticking \(name)")
            default: return L("Clicking \(name)")
            }
        case "browser_type":
            let text = quoted(args["text"] as? String ?? "")
            let field = fieldName(target, id: id)
            let submit = (args["submit"] as? Bool) == true || (args["submit"] as? String) == "true"
            return submit ? L("Typing “\(text)” into \(field) and submitting") : L("Typing “\(text)” into \(field)")
        case "browser_select":
            let option = quoted(args["option"] as? String ?? "")
            return L("Choosing “\(option)” in \(fieldName(target, id: id))")
        case "browser_press_key":
            return L("Pressing \(nonEmpty(args["key"]) ?? "a key")")
        case "browser_scroll":
            let direction = nonEmpty(args["direction"]) ?? "down"
            if id != nil { return L("Scrolling \(direction) in \(targetName(target, id: id))") }
            return L("Scrolling \(direction)")
        case "browser_back":
            return L("Going back")
        case "browser_wait":
            if let text = nonEmpty(args["text"]) { return L("Waiting for “\(quoted(text))” to appear") }
            return L("Waiting for the page")
        case BrowserChildTools.askUserToolName:
            return L("Waiting for you: \(nonEmpty(args["reason"]) ?? "the agent needs your help")")
        case BrowserChildTools.doneToolName:
            return L("Finishing up")
        default:
            return tool
        }
    }

    /// Whether a step worked, and what happened, from its result text.
    static func outcome(_ result: String) -> (success: Bool, detail: String?) {
        let line = result.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        if line.hasPrefix(BrowserStateFormatter.openTag) { return (true, nil) }
        if line == "[ok] done" { return (true, L("Done")) }
        if line.hasPrefix("[ok] ") {
            guard let arrow = line.range(of: " -> ", options: .backwards) else { return (true, nil) }
            return (true, capitalized(String(line[arrow.upperBound...])))
        }
        if line.hasPrefix("[denied]") { return (false, L("Declined")) }
        if line.hasPrefix("[blocked]") { return (false, L("Blocked by the approval policy")) }
        guard let failed = line.range(of: " failed: ") else { return (false, line.isEmpty ? nil : line) }
        var reason = String(line[failed.upperBound...])
        if let end = reason.range(of: ". ") { reason = String(reason[..<end.lowerBound]) }
        return (false, capitalized(reason))
    }

    private static func targetName(_ target: Target?, id: Int?) -> String {
        if let target, !target.name.isEmpty { return "“\(quoted(target.name))”" }
        if let target { return L("a \(target.role)") }
        return id.map { L("control \($0)") } ?? L("the page")
    }

    private static func fieldName(_ target: Target?, id: Int?) -> String {
        if let target, !target.name.isEmpty { return quoted(target.name) }
        if target != nil { return L("a field") }
        return id.map { L("control \($0)") } ?? L("a field")
    }

    private static func nonEmpty(_ raw: Any?) -> String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { return nil }
        return text
    }

    static func quoted(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > maxQuoted ? String(flat.prefix(maxQuoted - 1)) + "…" : flat
    }

    private static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }
}
