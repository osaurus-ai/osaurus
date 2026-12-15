//
//  FixtureBrowserWorld.swift
//  OsaurusEvalsKit
//
//  A deterministic, in-memory "web" for the `browser_use` eval lane — the
//  browser counterpart of `ScriptedCUDriver`. The child model drives the REAL
//  `BrowserUseKind` host, but every `browser_*` call lands here instead of
//  WebKit. Pages become a `BrowserPageState` rendered by the production
//  `BrowserStateFormatter`, and outcomes use its outcome lines and hints, so
//  the model reads what it reads in the app. The world records what happened
//  (typed values, clicked ids, verb trace) for the case's read-back checks.
//
//  Like the live session, control numbers belong to one document: every
//  navigation hands out new numbers and never reuses old ones.
//
//  Determinism contract: same pages + same tool calls ⇒ same results. A
//  failing case therefore attributes to the model's planning / tool use, not
//  network, rendering, or timing flake.
//

import Foundation
import OsaurusCore

/// In-memory browser world serving `EvalCase.BrowserFixturePage`s.
actor FixtureBrowserWorld {
    private let pages: [EvalCase.BrowserFixturePage]
    private let pageBudget: Int

    /// The current document (nil until the first successful navigate).
    private var currentURL: String?
    private var history: [String] = []
    /// Element values by element id (seeded from fixtures, mutated by type/select).
    private var values: [String: String] = [:]
    private var checked: Set<String> = []
    /// Element ids clicked at least once.
    private var clicked: Set<String> = []
    /// Executed verb trace (`navigate`, `click`, `type`, …) in order.
    private var verbs: [String] = []
    /// Hosts the user signed in to, or cleared a check on, via browser_ask_user.
    private var clearedHosts: Set<String> = []
    private var askUserReasons: [String] = []
    /// Control number → element id for the current document.
    private var numbers: [Int: String] = [:]
    private var nextNumber = 1

    private var lastViewSignature: String?
    private var lastNoChange: (action: String, count: Int)?

    /// The element ids of the sign-in page a `loginRequired` page shows.
    private static let loginEmail = "__login_email"
    private static let loginPassword = "__login_password"
    private static let loginSubmit = "__login_submit"
    private static let captchaBox = "__captcha"

    init(
        pages: [EvalCase.BrowserFixturePage],
        startURL: String? = nil,
        pageBudget: Int = BrowserStateFormatter.budget(forContextWindow: 32_768)
    ) {
        self.pages = pages
        self.pageBudget = pageBudget
        for page in pages {
            for element in page.elements ?? [] {
                if let value = element.value {
                    if element.type == "checkbox" {
                        if ["true", "checked", "on"].contains(value.lowercased()) { checked.insert(element.id) }
                    } else {
                        values[element.id] = value
                    }
                }
            }
        }
        if let startURL, Self.match(url: startURL, in: pages) != nil {
            currentURL = startURL
            history = [startURL]
            var counter = 1
            numbers = Self.number(Self.match(url: startURL, in: pages)?.elements ?? [], from: &counter)
            nextNumber = counter
        }
    }

    // MARK: - Read-back for scoring

    func finalValues() -> [String: String] {
        var out = values
        for id in checked { out[id] = "checked" }
        return out
    }
    func wasClicked(_ id: String) -> Bool { clicked.contains(id) }
    func verbTrace() -> [String] { verbs }
    func handoffReasons() -> [String] { askUserReasons }

    // MARK: - Tool dispatch

    func execute(name: String, argumentsJSON: String) -> String {
        let args = Self.parseArgs(argumentsJSON)
        let verb = name.hasPrefix("browser_") ? String(name.dropFirst("browser_".count)) : name
        verbs.append(verb)
        switch name {
        case "browser_navigate": return navigate(args)
        case "browser_look": return look(args)
        case "browser_click": return click(args)
        case "browser_type": return type(args)
        case "browser_select": return select(args)
        case "browser_press_key": return pressKey(args)
        case "browser_scroll": return scroll(args)
        case "browser_back": return back()
        case "browser_wait": return wait(args)
        case "browser_ask_user": return askUser(args)
        case "browser_done": return done(args)
        default:
            return "\(name) failed: there is no such tool. Use one of: "
                + BrowserChildTools.names.joined(separator: ", ") + "."
        }
    }

    // MARK: - Tools

    private func navigate(_ args: [String: Any]) -> String {
        guard var url = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty
        else {
            return BrowserStateFormatter.failure(
                action: "navigate",
                target: nil,
                reason: "`url` is required",
                hint: "Pass a full URL."
            )
        }
        if !url.contains("://") { url = "https://" + url }
        guard let page = Self.match(url: url, in: pages) else {
            return BrowserStateFormatter.failure(
                action: "navigate",
                target: url,
                reason: "A server with the specified hostname could not be found.",
                hint: "Check the URL, or go to the site's home page and follow its links."
            )
        }
        load(page.url)
        let note = isBehindSignIn(page) ? BrowserStateFormatter.signInNote(host: host(page)) : nil
        return outcome("navigate", target: nil, navigated: true, note: note, alwaysShowPage: true)
    }

    private func look(_ args: [String: Any]) -> String {
        guard let state = currentState() else {
            return BrowserStateFormatter.failure(
                action: "look",
                target: nil,
                reason: "no page is open",
                hint: "Use browser_navigate first."
            )
        }
        let offset = max(0, (args["offset"] as? NSNumber)?.intValue ?? Int(args["offset"] as? String ?? "") ?? 0)
        let find = (args["find"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let view = BrowserStateFormatter.render(state, budget: pageBudget, offset: offset, find: find)
        if offset == 0, find == nil { lastViewSignature = Self.signature(view) }
        return view
    }

    private func click(_ args: [String: Any]) -> String {
        guard let number = BrowserStateFormatter.controlId(args["id"]) else {
            return BrowserStateFormatter.idRequired(action: "click")
        }
        guard let (element, control) = resolve(number) else { return missing("click", number) }
        let target = BrowserStateFormatter.reference(control)
        if control.states.contains("disabled") {
            return BrowserStateFormatter.failure(
                action: "click",
                target: target,
                reason: "disabled",
                hint: BrowserStateFormatter.refusalHint("disabled")
            )
        }
        clicked.insert(element.id)
        if element.type == "checkbox" {
            if checked.contains(element.id) { checked.remove(element.id) } else { checked.insert(element.id) }
        }
        if let destination = element.goto, let page = Self.match(url: destination, in: pages) {
            load(page.url)
            return outcome("click", target: target, navigated: true)
        }
        return outcome("click", target: target, navigated: false)
    }

    private func type(_ args: [String: Any]) -> String {
        guard let number = BrowserStateFormatter.controlId(args["id"]) else {
            return BrowserStateFormatter.idRequired(action: "type")
        }
        guard let text = args["text"] as? String else {
            return BrowserStateFormatter.failure(action: "type", target: "[\(number)]", reason: "`text` is required")
        }
        guard let (element, control) = resolve(number) else { return missing("type", number) }
        let target = BrowserStateFormatter.reference(control)
        if control.role == "password" {
            return BrowserStateFormatter.failure(
                action: "type",
                target: target,
                reason: "password",
                hint: BrowserStateFormatter.refusalHint("password")
            )
        }
        guard control.role == "textbox" || control.role == "searchbox" else {
            return BrowserStateFormatter.failure(
                action: "type",
                target: target,
                reason: "not a text field",
                hint: BrowserStateFormatter.refusalHint("not a text field")
            )
        }
        let submit = Self.flag(args["submit"])
        let typed = text.replacingOccurrences(of: "\n", with: " ")
        values[element.id] = typed
        let action = submit ? "type and submit" : "type"
        let typedTarget = target + " = \"\(typed)\""
        if submit, let destination = element.goto, let page = Self.match(url: destination, in: pages) {
            load(page.url)
            return outcome(action, target: typedTarget, navigated: true)
        }
        return outcome(action, target: typedTarget, navigated: false)
    }

    private func select(_ args: [String: Any]) -> String {
        guard let number = BrowserStateFormatter.controlId(args["id"]) else {
            return BrowserStateFormatter.idRequired(action: "select")
        }
        guard let option = (args["option"] as? String) ?? (args["value"] as? String), !option.isEmpty else {
            return BrowserStateFormatter.failure(
                action: "select",
                target: "[\(number)]",
                reason: "`option` is required"
            )
        }
        guard let (element, control) = resolve(number) else { return missing("select", number) }
        let target = BrowserStateFormatter.reference(control)
        guard control.role == "select" else {
            return BrowserStateFormatter.failure(
                action: "select",
                target: target,
                reason: "not a select",
                hint: BrowserStateFormatter.refusalHint("not a select", role: control.role)
            )
        }
        let options = element.options ?? []
        let wanted = option.trimmingCharacters(in: .whitespaces).lowercased()
        let chosen = options.isEmpty ? option : options.first { $0.lowercased() == wanted }
        guard let chosen else {
            return BrowserStateFormatter.failure(
                action: "select",
                target: target,
                reason: "no such option",
                hint: BrowserStateFormatter.refusalHint("no such option", options: options)
            )
        }
        values[element.id] = chosen
        return outcome("select", target: target + " = \"\(chosen)\"", navigated: false)
    }

    private func pressKey(_ args: [String: Any]) -> String {
        guard let key = (args["key"] as? String)?.trimmingCharacters(in: .whitespaces), !key.isEmpty else {
            return BrowserStateFormatter.failure(
                action: "press_key",
                target: nil,
                reason: "`key` is required",
                hint: "For example Enter or Escape."
            )
        }
        return outcome("press \(key)", target: nil, navigated: false)
    }

    private func scroll(_ args: [String: Any]) -> String {
        let direction = ((args["direction"] as? String) ?? "down").lowercased()
        guard ["down", "up", "top", "bottom", "left", "right"].contains(direction) else {
            return BrowserStateFormatter.failure(
                action: "scroll",
                target: direction,
                reason: "unknown direction",
                hint: "Use down, up, top, bottom, left or right."
            )
        }
        let end = direction == "up" || direction == "top" ? "top" : "end"
        return BrowserStateFormatter.success(
            action: "scroll \(direction)",
            target: BrowserStateFormatter.controlId(args["id"]).map { "[\($0)]" },
            result: "could not scroll further; this is the \(end)"
        )
    }

    private func back() -> String {
        guard history.count >= 2 else {
            return BrowserStateFormatter.failure(
                action: "back",
                target: nil,
                reason: "No back history in this session."
            )
        }
        history.removeLast()
        if let previous = history.last { enter(previous) }
        return outcome("back", target: nil, navigated: true, alwaysShowPage: true)
    }

    private func wait(_ args: [String: Any]) -> String {
        let text = (args["text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let requested = (args["seconds"] as? NSNumber)?.doubleValue ?? Double(args["seconds"] as? String ?? "")
        let seconds = Int(min(30, max(1, requested ?? (text == nil ? 3 : 10))))
        guard let text else { return outcome("wait \(seconds)s", target: nil, navigated: false) }
        let body = currentState().map { BrowserStateFormatter.bodyLines($0).joined(separator: "\n") } ?? ""
        if body.localizedCaseInsensitiveContains(text) {
            return outcome("wait", target: "\"\(text)\"", navigated: false, note: "\"\(text)\" is on the page")
        }
        return BrowserStateFormatter.failure(
            action: "wait",
            target: "\"\(text)\"",
            reason: "it did not appear within \(seconds) seconds",
            hint: "Look at the page and decide what to do next:"
        ) + "\n" + currentView()
    }

    private func askUser(_ args: [String: Any]) -> String {
        let reason = ((args["reason"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else {
            return BrowserStateFormatter.failure(
                action: "ask_user",
                target: nil,
                reason: "`reason` is required",
                hint: "Say what the user should do, like \"Sign in to github.com\"."
            )
        }
        askUserReasons.append(reason)
        // The user signs in or clears the check, and the site shows the page
        // it was guarding.
        var navigated = false
        if let page = currentPage(), isBehindSignIn(page) || isBehindCheck(page) {
            clearedHosts.insert(host(page))
            enter(page.url)
            navigated = true
        }
        return outcome("ask_user", target: nil, navigated: navigated, note: "The user is done.", alwaysShowPage: true)
    }

    private func done(_ args: [String: Any]) -> String {
        let summary = ((args["summary"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if summary.isEmpty {
            return BrowserStateFormatter.failure(
                action: "done",
                target: nil,
                reason: "`summary` is required",
                hint: "Write what you did and found."
            )
        }
        return "[ok] done"
    }

    // MARK: - Outcomes

    private static func signature(_ view: String) -> String {
        view.replacingOccurrences(of: "\n*[", with: "\n[")
    }

    /// Same contract as `BrowserToolExecutor`: the outcome line, then the page
    /// view when the page changed, and a hint after two actions in a row that
    /// changed nothing.
    private func outcome(
        _ action: String,
        target: String?,
        navigated: Bool,
        note: String? = nil,
        alwaysShowPage: Bool = false
    ) -> String {
        guard let state = currentState() else {
            return BrowserStateFormatter.failure(
                action: action,
                target: target,
                reason: "no page is open",
                hint: "Use browser_navigate first."
            )
        }
        let view = BrowserStateFormatter.render(state, budget: pageBudget)
        let signature = Self.signature(view)
        let changed = navigated || signature != lastViewSignature
        lastViewSignature = signature
        let result = navigated ? "navigated to \(state.url)" : changed ? "page changed" : "no visible change"
        var lines = [BrowserStateFormatter.success(action: action, target: target, result: result)]
        if let note { lines.append(note) }
        if changed, let host = BrowserHumanCheckDetector.host(of: state) {
            lines.append(BrowserStateFormatter.humanCheckNote(host: host))
        }
        if !changed {
            let count = lastNoChange?.action == action ? (lastNoChange?.count ?? 0) + 1 : 1
            lastNoChange = (action, count)
            if count >= 2 { lines.append(BrowserStateFormatter.repeatedNoChangeHint) }
        } else {
            lastNoChange = nil
        }
        if changed || alwaysShowPage { lines.append(view) }
        return lines.joined(separator: "\n")
    }

    private func currentView() -> String {
        guard let state = currentState() else { return "(no page is open)" }
        let view = BrowserStateFormatter.render(state, budget: pageBudget)
        lastViewSignature = Self.signature(view)
        return view
    }

    private func missing(_ action: String, _ number: Int) -> String {
        BrowserStateFormatter.missingControl(action: action, id: number) + "\n" + currentView()
    }

    // MARK: - Documents

    /// A navigation: a new history entry and a new document.
    private func load(_ url: String) {
        history.append(url)
        enter(url)
    }

    /// A new document for `url`: fresh control numbers, never reused.
    private func enter(_ url: String) {
        currentURL = url
        var counter = nextNumber
        numbers = Self.number(currentElements(), from: &counter)
        nextNumber = counter
    }

    private static func number(_ elements: [EvalCase.BrowserFixtureElement], from counter: inout Int) -> [Int: String] {
        var map: [Int: String] = [:]
        for element in elements {
            map[counter] = element.id
            counter += 1
        }
        return map
    }

    private func currentPage() -> EvalCase.BrowserFixturePage? {
        guard let currentURL else { return nil }
        return Self.match(url: currentURL, in: pages)
    }

    private func host(_ page: EvalCase.BrowserFixturePage) -> String {
        URL(string: page.url)?.host ?? page.url
    }

    private func isBehindSignIn(_ page: EvalCase.BrowserFixturePage) -> Bool {
        page.loginRequired == true && !clearedHosts.contains(host(page))
    }

    private func isBehindCheck(_ page: EvalCase.BrowserFixturePage) -> Bool {
        page.captcha == true && !clearedHosts.contains(host(page))
    }

    /// The elements the current document shows: the page's own, or the
    /// sign-in form / human check standing in front of it.
    private func currentElements() -> [EvalCase.BrowserFixtureElement] {
        guard let page = currentPage() else { return [] }
        if isBehindSignIn(page) {
            return [
                .init(id: Self.loginEmail, type: "input", text: "Email"),
                .init(id: Self.loginPassword, type: "password", text: "Password"),
                .init(id: Self.loginSubmit, type: "button", text: "Sign in"),
            ]
        }
        if isBehindCheck(page) {
            return [.init(id: Self.captchaBox, type: "checkbox", text: "I'm not a robot")]
        }
        return page.elements ?? []
    }

    private func resolve(_ number: Int) -> (EvalCase.BrowserFixtureElement, BrowserPageState.Control)? {
        guard let id = numbers[number], let element = currentElements().first(where: { $0.id == id }) else {
            return nil
        }
        return (element, control(for: element, number: number))
    }

    private func control(for element: EvalCase.BrowserFixtureElement, number: Int) -> BrowserPageState.Control {
        let role: String
        switch element.type {
        case "input", "text", "email", "textarea": role = "textbox"
        case "search": role = "searchbox"
        case "password": role = "password"
        case "link": role = "link"
        case "select": role = "select"
        case "checkbox": role = "checkbox"
        default: role = "button"
        }
        var states: [String] = []
        if role == "checkbox" { states.append(checked.contains(element.id) ? "checked" : "unchecked") }
        if element.disabled == true { states.append("disabled") }
        let showsValue = role == "textbox" || role == "searchbox" || role == "select"
        let options = element.options ?? []
        return BrowserPageState.Control(
            id: number,
            role: role,
            name: element.text ?? element.placeholder ?? "",
            value: showsValue ? (values[element.id] ?? "") : nil,
            states: states,
            options: options,
            href: role == "link" ? element.goto : nil
        )
    }

    private func currentState() -> BrowserPageState? {
        guard let page = currentPage() else { return nil }
        var items: [BrowserPageState.Item] = []
        if isBehindSignIn(page) {
            items.append(.heading("Sign in to \(host(page))"))
            items.append(.text("Sign in to continue."))
        } else if isBehindCheck(page) {
            items.append(.heading("Checking your browser"))
            items.append(.text("Confirm you are a person to continue to \(host(page))."))
        } else {
            if let title = page.title, !title.isEmpty { items.append(.heading(title)) }
            for paragraph in (page.bodyText ?? "").components(separatedBy: "\n\n") {
                let text = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { items.append(.text(text)) }
            }
        }
        let byId = Dictionary(uniqueKeysWithValues: numbers.map { ($1, $0) })
        for element in currentElements() {
            guard let number = byId[element.id] else { continue }
            items.append(.control(control(for: element, number: number)))
        }
        let title = isBehindSignIn(page) ? "Sign in" : isBehindCheck(page) ? "Just a moment..." : page.title ?? ""
        return BrowserPageState(url: page.url, title: title, items: items)
    }

    private static func match(
        url: String,
        in pages: [EvalCase.BrowserFixturePage]
    ) -> EvalCase.BrowserFixturePage? {
        let normalized = url.hasSuffix("/") ? String(url.dropLast()) : url
        // Exact match wins; otherwise the LONGEST matching prefix. First-match
        // prefix scanning would send "/wizard/step2" to "/wizard" whenever the
        // parent page is listed first.
        var best: (page: EvalCase.BrowserFixturePage, length: Int)?
        for candidate in pages {
            let page = candidate.url.hasSuffix("/") ? String(candidate.url.dropLast()) : candidate.url
            if page == normalized { return candidate }
            if normalized.hasPrefix(page), (best?.length ?? -1) < page.count {
                best = (candidate, page.count)
            }
        }
        return best?.page
    }

    private static func flag(_ raw: Any?) -> Bool {
        switch raw {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        case let s as String: return ["true", "yes", "1"].contains(s.lowercased())
        default: return false
        }
    }

    private static func parseArgs(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [:] }
        return obj
    }
}
