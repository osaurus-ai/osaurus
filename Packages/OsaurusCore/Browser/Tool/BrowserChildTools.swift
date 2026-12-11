//
//  BrowserChildTools.swift
//  OsaurusCore — Native Browser Use
//
//  The private tools a `browser_use` child sees. Never registered in
//  `ToolRegistry`; only the nested runner's toolset carries them, so the
//  parent schema stays at one tool (`browser_use`).
//
//  Eleven tools with one or two arguments each, sized for local models:
//  every action answers with one outcome line and, when the page changed,
//  the page view with numbered controls the next call refers to.
//

import Foundation

public enum BrowserChildTools {
    static let doneToolName = "browser_done"
    static let askUserToolName = "browser_ask_user"

    static var all: [Tool] {
        [
            tool(
                "browser_navigate",
                "Open a URL. Returns the page with its controls numbered like [3] button \"Send\".",
                properties: ["url": string("The full URL, like https://example.com/page")],
                required: ["url"]
            ),
            tool(
                "browser_look",
                "Show the current page again. On a long page, `offset` continues where the view was "
                    + "cut and `find` lists only the lines that contain some text.",
                properties: [
                    "offset": integer("Character position to continue from, as given in the page view"),
                    "find": string("Text to search for on the whole page"),
                ]
            ),
            tool(
                "browser_click",
                "Click a control by its number from the page view.",
                properties: ["id": integer("The control's number, like 3 for [3]")],
                required: ["id"]
            ),
            tool(
                "browser_type",
                "Type into a text field by its number, replacing what is there. Set `submit` to "
                    + "press Enter afterwards (to search or send a form).",
                properties: [
                    "id": integer("The field's number, like 3 for [3]"),
                    "text": string("The text to type"),
                    "submit": bool("Press Enter after typing (default false)"),
                ],
                required: ["id", "text"]
            ),
            tool(
                "browser_select",
                "Choose an option in a dropdown (a select control) by its number.",
                properties: [
                    "id": integer("The dropdown's number"),
                    "option": string("The option's text, as listed after options:"),
                ],
                required: ["id", "option"]
            ),
            tool(
                "browser_press_key",
                "Press a key on the focused control: Enter, Escape, Tab, ArrowDown, ArrowUp, "
                    + "Backspace, or a combination like cmd+a.",
                properties: ["key": string("The key name")],
                required: ["key"]
            ),
            tool(
                "browser_scroll",
                "Scroll the page to see more of it. Give `id` to scroll a list or panel instead "
                    + "of the page.",
                properties: [
                    "direction": enumString(["down", "up", "top", "bottom", "left", "right"], "Where to scroll"),
                    "id": integer("Optional: a control inside the list or panel to scroll"),
                ],
                required: ["direction"]
            ),
            tool(
                "browser_back",
                "Go back to the previous page. From a popup window's first page, close it and "
                    + "return to the page that opened it.",
                properties: [:]
            ),
            tool(
                "browser_wait",
                "Wait for something to load. Give `text` to wait until it appears on the page, or "
                    + "`seconds` to wait a fixed time.",
                properties: [
                    "text": string("Text to wait for"),
                    "seconds": integer("How long to wait, up to 30 (default 10 with text, else 3)"),
                ]
            ),
            tool(
                askUserToolName,
                "Hand the browser to the user for something only they can do: sign in, choose a "
                    + "file to upload, solve a CAPTCHA, or make a choice the goal leaves open. Waits "
                    + "until they are done.",
                properties: ["reason": string("What the user should do, like \"Sign in to github.com\"")],
                required: ["reason"]
            ),
            tool(
                doneToolName,
                "Finish. Call this once the goal is done, or when it cannot be done.",
                properties: [
                    "summary": string(
                        "What you did and found, with the concrete facts the goal asked for"
                    ),
                    "success": bool("True if the goal was achieved"),
                ],
                required: ["summary", "success"]
            ),
        ]
    }

    public static var names: [String] { all.map { $0.function.name } }

    // MARK: - Schema helpers

    private static func tool(
        _ name: String,
        _ description: String,
        properties: [String: JSONValue],
        required: [String] = []
    ) -> Tool {
        Tool(
            type: "function",
            function: ToolFunction(
                name: name,
                description: description,
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object(properties),
                    "required": .array(required.map { .string($0) }),
                ])
            )
        )
    }

    private static func string(_ description: String) -> JSONValue {
        .object(["type": .string("string"), "description": .string(description)])
    }

    private static func integer(_ description: String) -> JSONValue {
        .object(["type": .string("integer"), "description": .string(description)])
    }

    private static func bool(_ description: String) -> JSONValue {
        .object(["type": .string("boolean"), "description": .string(description)])
    }

    private static func enumString(_ values: [String], _ description: String) -> JSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description),
        ])
    }
}
