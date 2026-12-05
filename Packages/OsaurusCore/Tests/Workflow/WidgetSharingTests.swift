//
//  WidgetSharingTests.swift
//  OsaurusCoreTests
//
//  Widgets shared with their workflow: export keeps the view and its
//  invented sample and nothing from a run, a file round-trips at format
//  7, "What gets shared" names the widget, and a widget this build cannot
//  read is left out on import while the workflow and its other widgets
//  still install.
//

import Foundation
import Testing

@testable import OsaurusCore

private func json(_ text: String) -> JSONValue { widgetJSON(text) }

private func widget(_ components: String, id: String = "kind", sample: JSONValue? = nil) throws -> WorkflowWidget {
    var widget = try WorkflowWidget.decode(
        json(#"{"id": "\#(id)", "title": "Intake", "catalog": "osaurus.home/1", "components": \#(components)}"#))
    widget.sample = sample
    return widget
}

private let statWidget = #"[{"id": "root", "component": "Stat", "value": {"@path": "/category"}, "label": "kind"}]"#

private func template(_ widgets: [WorkflowWidget]) -> Template {
    var definition = WF.intake()
    definition.widgets = widgets
    return WF.template(definition, name: "Intake \(UUID().uuidString.prefix(6))").sealed()
}

@Suite(.serialized)
@MainActor
struct WidgetSharingTests {
    @Test func exportKeepsTheViewAndItsSampleAndNoRunOutput() throws {
        let sample = json(#"{"category": "new"}"#)
        let original = try widget(statWidget, sample: sample)
        let exported = TemplateExportSanitizer.sanitized(template([original]))
        #expect(exported.workflow?.widgets == [original])
        let encoded = try #require(exported.workflow?.widgets.first?.jsonValue.objectValue)
        #expect(Set(encoded.keys).isSubset(of: WorkflowWidget.fieldNames), "a widget has nowhere to hold a run's output")
        #expect(encoded["sample"] == sample)
    }

    @Test func aTemplateWithWidgetsIsFormatSeven() throws {
        #expect(template([try widget(statWidget)]).formatVersion == 7)
        #expect(template([]).formatVersion < 7)
    }

    @Test func whatGetsSharedNamesTheWidgets() throws {
        let one = WorkflowShareSummary.make(template([try widget(statWidget)]), includesExampleRuns: false)
        #expect(one.shared.contains("Its Home widget, with sample data, not your results"))
        let two = WorkflowShareSummary.make(
            template([try widget(statWidget), try widget(statWidget, id: "other")]), includesExampleRuns: false)
        #expect(two.shared.contains("Its 2 Home widgets, with sample data, not your results"))
        let none = WorkflowShareSummary.make(template([]), includesExampleRuns: false)
        #expect(!none.shared.contains { $0.contains("Home widget") })
    }

    @Test func widgetsRoundTripThroughAFile() throws {
        let outgoing = TemplateExportSanitizer.sanitized(
            template([try widget(statWidget, sample: json(#"{"category": "new"}"#)), try widget(statWidget, id: "other")]))
        let incoming = try Template.parse(try outgoing.jsonString())
        let definition = try #require(incoming.workflow)
        #expect(definition.widgets == outgoing.workflow?.widgets)
        #expect(WidgetSharing.readable(definition).count == 2)
        #expect(!WidgetSharing.leavesOut(definition))
        #expect(WidgetSharing.leavingOutUnreadable(incoming) == incoming, "readable widgets are left alone")
        #expect(incoming.hashIsValid)
    }

    @Test func aWidgetThatDoesNotDecodeIsLeftOut() throws {
        func breakingTheCatalog(_ value: JSONValue) -> JSONValue {
            switch value {
            case .object(var o):
                if o["catalog"] == .string(WorkflowWidget.catalogID), o["id"] == .string("other") { o["catalog"] = .number(7) }
                return .object(o.mapValues(breakingTheCatalog))
            case .array(let list):
                return .array(list.map(breakingTheCatalog))
            default:
                return value
            }
        }
        let file = breakingTheCatalog(
            json(try template([try widget(statWidget), try widget(statWidget, id: "other")]).jsonString()))
        let incoming = try Template.parse(file.compactJSONString)
        let definition = try #require(incoming.workflow)
        #expect(definition.widgets.map(\.id) == ["kind"], "the readable one stays")
        #expect(definition.widgetLeftOut, "the file had a widget this build could not read")
        #expect(WidgetSharing.leavesOut(definition))
        #expect(!WorkflowDefinition().widgetLeftOut)
    }

    /// An unknown component is left out on import; the workflow imports
    /// and installs without it.
    @Test func anUnknownComponentIsLeftOutAndTheWorkflowStillInstalls() throws {
        let unknown = try widget(#"[{"id": "root", "component": "Map", "center": "here"}]"#, id: "map")
        #expect(!WidgetValidator.shapeIssues(unknown).isEmpty)
        let incoming = try Template.parse(try template([unknown, try widget(statWidget)]).jsonString())
        let read = try #require(incoming.workflow)
        #expect(WidgetSharing.leavesOut(read))

        let saved = try TemplateStore.shared.importTemplate(incoming)
        defer { try? TemplateStore.shared.delete(id: saved.id) }
        let definition = try #require(saved.workflow)
        #expect(definition.widgets.map(\.id) == ["kind"])
        #expect(saved.hashIsValid)
        #expect(WorkflowValidator.validate(definition, allowPlaceholders: false).isEmpty)

        let installed = try InstalledWorkflowStore.shared.install(saved, bindings: InstallBindings())
        defer { InstalledWorkflowStore.shared.delete(id: installed.id) }
        #expect(installed.definition.widgets.map(\.id) == ["kind"])
        #expect(installed.definition.nodes.count == read.nodes.count)
    }

    @Test func setupOffersTheWidgetsOfWhatItInstalls() throws {
        let with = template([try widget(statWidget)])
        let without = template([])
        func subject(_ template: Template, _ mode: WorkflowSetupSubject.Mode = .install) -> WorkflowSetupSubject {
            WorkflowSetupSubject(mode: mode, template: template, bindings: InstallBindings(), name: template.name)
        }
        let offered = SetupWidgetOfferRow.offered([subject(with), subject(without), subject(with, .update(UUID()))])
        #expect(offered == [with.id], "only new installs that bring a widget")
    }
}
