//
//  WidgetForm.swift
//  osaurus
//
//  What a widget's own inputs hold, as `/form` reads them, and the run
//  they start. A Choice always has one of its options picked and a Toggle
//  is on or off, so what the widget shows is what a run gets. Empty text
//  is left out, so a required input it should fill opens the usual form.
//

import Foundation

public enum WidgetForm {
    /// `/form`: what the person set over the block's `form_defaults`, by
    /// input name.
    public static func values(_ widget: WorkflowWidget, typed: [String: JSONValue]) -> [String: JSONValue] {
        var values: [String: JSONValue] = [:]
        for input in widget.components where WidgetCatalog.inputComponents.contains(input.component) {
            guard let name = input.string("name") else { continue }
            var value = typed[name] ?? widget.formDefaults?[name]
            switch input.component {
            case "TextField":
                if let s = value?.stringValue, s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { value = nil }
            case "Choice":
                let options = (input["options"]?.arrayValue ?? []).compactMap { $0.objectValue?["value"] }
                if value.map({ !options.contains($0) }) ?? true { value = options.first }
            case "Toggle":
                if value?.boolValue == nil { value = .bool(false) }
            default:
                break
            }
            if let value { values[name] = value }
        }
        return values
    }

    /// The widget's own run button: the first `Button` whose action is
    /// `run`. Return in a text field and the frame's run use it, so they
    /// pass the same inputs.
    public static func runButton(_ widget: WorkflowWidget) -> WidgetComponent? {
        widget.components.first {
            $0.component == "Button" && $0["action"]?.objectValue?["type"]?.stringValue == "run"
        }
    }
}
