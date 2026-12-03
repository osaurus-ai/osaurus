//
//  WidgetSharingTests.swift
//  OsaurusCoreTests
//
//  A widget shared with its workflow: export keeps the block but only a
//  placeholder sample, a file round-trips, and a block this build cannot
//  read is left out on import while the workflow still installs.
//

import Foundation
import Testing

@testable import OsaurusCore

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func widget(_ components: String, sample: WorkflowWidget.Sample? = nil) throws -> WorkflowWidget {
    var widget = try WorkflowWidget.decode(
        json(
            """
            {"version": 1, "catalog": "osaurus.widget/1", "title": "Intake", "sizes": ["small"],
             "roots": {"small": "root"}, "components": \(components)}
            """))
    widget.sample = sample
    return widget
}

private let statWidget = #"[{"id": "root", "component": "Stat", "value": {"@path": "/output/category"}, "label": "kind"}]"#

private func template(_ widget: WorkflowWidget?) -> Template {
    var definition = WF.intake()
    definition.widget = widget
    return WF.template(definition, name: "Intake \(UUID().uuidString.prefix(6))").sealed()
}

@Suite(.serialized)
@MainActor
struct WidgetSharingTests {
    @Test func exportKeepsTheWidgetButOnlyAPlaceholderSample() throws {
        let real = WorkflowWidget.Sample(output: .object(["category": .string("Acme Corp, Jane Roe")]))
        let exported = TemplateExportSanitizer.sanitized(template(try widget(statWidget, sample: real)))
        let kept = try #require(exported.workflow?.widget)
        #expect(kept.sample == nil, "a real result never leaves in the sample")
        #expect(kept.components.count == 1)

        let placeholder = WorkflowWidget.Sample(output: .object(["category": .string("Example Co")]), placeholder: true)
        let withPlaceholder = TemplateExportSanitizer.sanitized(template(try widget(statWidget, sample: placeholder)))
        #expect(withPlaceholder.workflow?.widget?.sample == placeholder)
    }

    @Test func aWidgetRoundTripsThroughAFile() throws {
        let placeholder = WorkflowWidget.Sample(output: .object(["category": .string("Example Co")]), placeholder: true)
        let outgoing = TemplateExportSanitizer.sanitized(template(try widget(statWidget, sample: placeholder)))
        let incoming = try Template.parse(try outgoing.jsonString())
        let definition = try #require(incoming.workflow)
        #expect(definition.widget == outgoing.workflow?.widget)
        #expect(WidgetSharing.readable(definition) != nil)
        #expect(!WidgetSharing.leavesOut(definition))
        #expect(WidgetSharing.leavingOutUnreadable(incoming) == incoming, "a readable widget is left alone")
    }

    @Test func aBlockThatDoesNotDecodeIsLeftOut() throws {
        func breakingTheCatalog(_ value: JSONValue) -> JSONValue {
            switch value {
            case .object(var o):
                if o["catalog"] == .string(WorkflowWidget.catalogID) { o["catalog"] = .number(7) }
                return .object(o.mapValues(breakingTheCatalog))
            case .array(let list):
                return .array(list.map(breakingTheCatalog))
            default:
                return value
            }
        }
        let file = breakingTheCatalog(json(try template(try widget(statWidget)).jsonString()))
        let incoming = try Template.parse(file.compactJSONString)
        let definition = try #require(incoming.workflow)
        #expect(definition.widget == nil)
        #expect(definition.widgetLeftOut, "the file had a widget this build could not read")
        #expect(WidgetSharing.leavesOut(definition))
        #expect(!WorkflowDefinition().widgetLeftOut)
    }

    /// An unknown component is left out on import; the workflow imports
    /// and installs without it.
    @Test func anUnknownComponentIsLeftOutAndTheWorkflowStillInstalls() throws {
        let unknown = try widget(#"[{"id": "root", "component": "Map", "center": "here"}]"#)
        #expect(!WidgetValidator.shapeIssues(unknown).isEmpty)
        let incoming = try Template.parse(try template(unknown).jsonString())
        let read = try #require(incoming.workflow)
        #expect(WidgetSharing.leavesOut(read))

        let saved = try TemplateStore.shared.importTemplate(incoming)
        defer { try? TemplateStore.shared.delete(id: saved.id) }
        let definition = try #require(saved.workflow)
        #expect(definition.widget == nil)
        #expect(saved.hashIsValid)
        #expect(WorkflowValidator.validate(definition, allowPlaceholders: false).isEmpty)

        let installed = try InstalledWorkflowStore.shared.install(saved, bindings: InstallBindings())
        defer { InstalledWorkflowStore.shared.delete(id: installed.id) }
        #expect(installed.definition.widget == nil)
        #expect(installed.definition.nodes.count == read.nodes.count)
    }

    @Test func importingWithTheBoxCheckedPutsTheWidgetOnTheBoard() throws {
        let name = "home-board-import-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let board = HomeBoardStore(defaults: defaults, installed: nil, hosted: nil)
        board.workflowsChanged([])

        let wide = try WorkflowWidget.decode(
            json(
                """
                {"version": 1, "catalog": "osaurus.widget/1", "sizes": ["wide", "small"], "default_size": "wide",
                 "roots": {"wide": "root", "small": "root"}, "components": \(statWidget)}
                """))
        let imported = template(wide)
        board.addWhenInstalled(templateID: imported.id)
        #expect(board.entries.isEmpty, "waits until setup installs it")

        let installed = InstalledWorkflow(template: imported, bindings: InstallBindings())
        board.workflowsChanged([installed])
        #expect(board.entries == [HomeBoardEntry(workflowID: installed.id, size: .wide)])

        board.remove(installed.id)
        board.workflowsChanged([installed])
        #expect(board.entries.isEmpty, "joins once")
    }
}
