//
//  WidgetForm.swift
//  osaurus
//
//  What the popover a `run` action's fields open holds, and the input
//  the run gets. A choice always has one of its options picked and a
//  toggle is on or off, so what the form shows is what the run gets.
//  Empty text is left out, so a required input it should fill opens the
//  workflow's usual form.
//

import Foundation

public enum WidgetForm {
    /// The run's input: the action's fixed `input`, then what the person
    /// set in each field.
    public static func input(
        fields: [WidgetRunField], typed: [String: JSONValue], base: [String: JSONValue] = [:]
    ) -> [String: JSONValue] {
        var values = base
        for field in fields {
            var value = typed[field.name] ?? field.startingValue
            switch field.kind {
            case .text:
                if let s = value?.stringValue, s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { value = nil }
            case .choice:
                let options = field.options.map(\.value)
                if value.map({ !options.contains($0) }) ?? true { value = options.first }
            case .toggle:
                if value?.boolValue == nil { value = .bool(false) }
            }
            if let value { values[field.name] = value } else { values.removeValue(forKey: field.name) }
        }
        return values
    }
}
