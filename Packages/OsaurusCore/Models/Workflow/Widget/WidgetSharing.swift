//
//  WidgetSharing.swift
//  osaurus
//
//  A widget travels with its workflow. On the way out it keeps `sample`
//  only when the Architect marked it as placeholder data, so a real
//  result never leaves in it. On the way in, a block this build cannot
//  read is left out and the workflow imports without it. The board and
//  `/form` are never part of a template.
//

import Foundation

public enum WidgetSharing {
    /// The block as it is exported.
    public static func exported(_ widget: WorkflowWidget) -> WorkflowWidget {
        var copy = widget
        if copy.sample?.placeholder != true { copy.sample = nil }
        return copy
    }

    /// The widget `definition` brings that this build can draw.
    public static func readable(_ definition: WorkflowDefinition) -> WorkflowWidget? {
        guard let widget = definition.widget, widget.isDrawable, WidgetValidator.shapeIssues(widget).isEmpty else {
            return nil
        }
        return widget
    }

    /// Whether `definition` came with a widget this build cannot read.
    public static func leavesOut(_ definition: WorkflowDefinition) -> Bool {
        definition.widgetLeftOut || (definition.widget != nil && readable(definition) == nil)
    }

    /// `template` with any widget this build cannot read left out, its own
    /// and its bundled workflows'. A signed template is the signer's exact
    /// content, so it stays as it is and its widget simply never draws.
    public static func leavingOutUnreadable(_ template: Template) -> Template {
        guard template.author?.isSigned != true else { return template }
        var copy = template
        var changed = false
        if case .workflow(var definition) = template.payload, definition.widget != nil, leavesOut(definition) {
            definition.widget = nil
            definition.widgetLeftOut = true
            copy.payload = .workflow(definition)
            changed = true
        }
        let bundled = template.bundled.map(leavingOutUnreadable)
        if bundled != template.bundled {
            copy.bundled = bundled
            changed = true
        }
        return changed ? copy.sealed() : copy
    }
}
