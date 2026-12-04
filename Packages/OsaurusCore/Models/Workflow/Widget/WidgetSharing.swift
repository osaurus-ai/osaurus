//
//  WidgetSharing.swift
//  osaurus
//
//  Widgets travel with their workflow: the view and its invented
//  `sample`, never a run's output (a widget has nowhere to hold one). On
//  the way in, a widget this build cannot read is left out and the
//  workflow imports without it. The board is never part of a template.
//

import Foundation

public enum WidgetSharing {
    /// Whether `sample` is `output`, a run's real result, rather than one
    /// the Architect invented.
    public static func isRunOutput(_ sample: JSONValue, _ output: JSONValue) -> Bool {
        guard sample != .null, sample != .object([:]) else { return false }
        return sample == output
    }

    /// The widgets `definition` brings that this build can draw.
    public static func readable(_ definition: WorkflowDefinition) -> [WorkflowWidget] {
        definition.widgets.filter { $0.isDrawable && WidgetValidator.shapeIssues($0).isEmpty }
    }

    /// Whether `definition` came with a widget this build cannot read.
    public static func leavesOut(_ definition: WorkflowDefinition) -> Bool {
        definition.widgetLeftOut || readable(definition).count != definition.widgets.count
    }

    /// `template` with any widget this build cannot read left out, its own
    /// and its bundled workflows'. A signed template is the signer's exact
    /// content, so it stays as it is and those widgets simply never draw.
    public static func leavingOutUnreadable(_ template: Template) -> Template {
        guard template.author?.isSigned != true else { return template }
        var copy = template
        var changed = false
        if case .workflow(var definition) = template.payload, leavesOut(definition) {
            let readable = readable(definition)
            if readable.count != definition.widgets.count {
                definition.widgets = readable
                definition.widgetLeftOut = true
                copy.payload = .workflow(definition)
                changed = true
            }
        }
        let bundled = template.bundled.map(leavingOutUnreadable)
        if bundled != template.bundled {
            copy.bundled = bundled
            changed = true
        }
        return changed ? copy.sealed() : copy
    }
}
