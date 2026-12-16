//
//  InstanceActions.swift
//  osaurus
//
//  Dock-menu Instance actions. Each one records intent in the registry, then
//  restarts Osaurus so `InstanceLauncher` applies it before any service runs.
//  Only deleting an Instance that is not open anywhere happens in place.
//

import AppKit
import Foundation
import OsaurusRepository

enum InstanceEditError: Error, Equatable {
    case defaultInstance
    case unknownInstance
    case emptyName
    case duplicateName
    case inUseElsewhere(bundleIds: [String])
}

enum InstanceDeleteMode: Equatable {
    /// The Instance was not open; the caller removes it now.
    case immediate
    /// The Instance is the current one; it is removed on the next launch.
    case afterRelaunch
}

extension OsaurusInstanceRegistryDocument {
    static let maxInstanceNameLength = 60

    func validatedName(_ raw: String, renaming id: String? = nil) throws -> String {
        let name = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxInstanceNameLength))
        guard !name.isEmpty else { throw InstanceEditError.emptyName }
        let taken = instances.contains { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if taken || name.caseInsensitiveCompare(InstanceActions.defaultInstanceName) == .orderedSame {
            throw InstanceEditError.duplicateName
        }
        return name
    }

    /// Registers a new Instance and makes it the bundle's active one.
    mutating func createInstance(named raw: String, bundleId: String) throws -> String {
        let name = try validatedName(raw)
        let id = InstanceRegistry.newInstanceId()
        instances.append(OsaurusInstance(id: id, name: name))
        active[bundleId] = id
        return id
    }

    mutating func renameInstance(_ id: String, to raw: String) throws {
        guard id != InstanceRegistry.defaultInstanceId else { throw InstanceEditError.defaultInstance }
        guard let index = instances.firstIndex(where: { $0.id == id }) else { throw InstanceEditError.unknownInstance }
        instances[index].name = try validatedName(raw, renaming: id)
    }

    mutating func requestSwitch(to id: String, bundleId: String) throws {
        guard id == InstanceRegistry.defaultInstanceId || instance(id: id) != nil else { throw InstanceEditError.unknownInstance }
        active[bundleId] = id
    }

    mutating func requestReset(of id: String, bundleId: String) throws {
        try checkEditable(id, bundleId: bundleId)
        pending[bundleId, default: []].append(OsaurusInstancePendingOperation(kind: .reset, instanceId: id))
    }

    mutating func requestDelete(of id: String, bundleId: String, currentInstanceId: String) throws -> InstanceDeleteMode {
        try checkEditable(id, bundleId: bundleId)
        guard id == currentInstanceId else { return .immediate }
        active[bundleId] = InstanceRegistry.defaultInstanceId
        pending[bundleId, default: []].append(OsaurusInstancePendingOperation(kind: .delete, instanceId: id))
        return .afterRelaunch
    }

    private func checkEditable(_ id: String, bundleId: String) throws {
        guard id != InstanceRegistry.defaultInstanceId else { throw InstanceEditError.defaultInstance }
        guard instance(id: id) != nil else { throw InstanceEditError.unknownInstance }
        let others = otherBundlesUsing(instanceId: id, excluding: bundleId)
        guard others.isEmpty else { throw InstanceEditError.inUseElsewhere(bundleIds: others) }
    }
}

@MainActor
enum InstanceActions {
    nonisolated static var defaultInstanceName: String { L("Default Instance") }
    /// Posted after an edit that doesn't restart Osaurus (rename, deleting
    /// another Instance), so the menu bar's Instance submenu reloads.
    nonisolated static let changed = Notification.Name("osaurusInstancesChanged")

    static var bundleId: String { InstanceRegistry.currentBundleId }
    static var currentInstanceId: String { InstanceRegistry.activeInstanceId() }

    /// Instances work only in a normal launch: test-root and keychain-free
    /// proof launches keep their own hermetic roots.
    static var isAvailable: Bool {
        InstanceRegistry.isEnabled && Bundle.main.bundleIdentifier != nil
    }

    static func displayName(of id: String, in document: OsaurusInstanceRegistryDocument?) -> String {
        if id == InstanceRegistry.defaultInstanceId { return defaultInstanceName }
        return document?.instance(id: id)?.name ?? defaultInstanceName
    }

    // MARK: - Menu entry points

    static func promptCreate() {
        guard var document = loadForEditing() else { return }
        guard
            let name = promptForName(
                title: L("New Instance"),
                message: L(
                    "An Instance has its own chats, agents, settings, and saved keys. Osaurus restarts into the new Instance and shows setup."
                ),
                confirm: L("Create and Restart"),
                initial: ""
            )
        else { return }
        do {
            _ = try document.createInstance(named: name, bundleId: bundleId)
            try InstanceRegistry.save(document)
        } catch {
            showError(error)
            return
        }
        FeatureTelemetry.instanceCreated()
        relaunch()
    }

    static func promptRenameCurrent() {
        guard var document = loadForEditing() else { return }
        let id = currentInstanceId
        guard
            let name = promptForName(
                title: L("Rename Instance"),
                message: L("Choose a new name for this Instance."),
                confirm: L("Rename"),
                initial: displayName(of: id, in: document)
            )
        else { return }
        do {
            try document.renameInstance(id, to: name)
            try InstanceRegistry.save(document)
            NotificationCenter.default.post(name: changed, object: nil)
        } catch {
            showError(error)
        }
    }

    static func confirmSwitch(to id: String) {
        guard id != currentInstanceId, var document = loadForEditing() else { return }
        let name = displayName(of: id, in: document)
        guard
            confirm(
                title: L("Switch to “\(name)”?"),
                message: L("Osaurus will quit and reopen in this Instance. Running chats and workflows will stop."),
                confirm: L("Switch and Restart"),
                destructive: false
            )
        else { return }
        do {
            try document.requestSwitch(to: id, bundleId: bundleId)
            try InstanceRegistry.save(document)
        } catch {
            showError(error)
            return
        }
        FeatureTelemetry.instanceSwitched()
        relaunch()
    }

    static func confirmResetCurrent() {
        guard var document = loadForEditing() else { return }
        let id = currentInstanceId
        let name = displayName(of: id, in: document)
        guard
            confirm(
                title: L("Reset “\(name)”?"),
                message: L(
                    "This deletes everything in this Instance, including its chats, agents, settings, and saved keys, then restarts Osaurus into setup. Other Instances are not affected."
                ),
                confirm: L("Reset and Restart"),
                destructive: true
            )
        else { return }
        do {
            try document.requestReset(of: id, bundleId: bundleId)
            try InstanceRegistry.save(document)
        } catch {
            showError(error)
            return
        }
        relaunch()
    }

    static func confirmDelete(_ id: String) {
        guard var document = loadForEditing() else { return }
        let name = displayName(of: id, in: document)
        let isCurrent = id == currentInstanceId
        let message =
            isCurrent
            ? L(
                "This permanently deletes the Instance and everything in it, including its saved keys. Osaurus will restart in the Default Instance."
            )
            : L("This permanently deletes the Instance and everything in it, including its saved keys.")
        guard confirm(title: L("Delete “\(name)”?"), message: message, confirm: L("Delete"), destructive: true)
        else { return }
        do {
            let mode = try document.requestDelete(of: id, bundleId: bundleId, currentInstanceId: currentInstanceId)
            if mode == .immediate {
                InstanceLauncher.removeInstance(id, from: &document)
            }
            try InstanceRegistry.save(document)
            FeatureTelemetry.instanceDeleted(mode: mode == .immediate ? "immediate" : "after_relaunch")
            if mode == .afterRelaunch { relaunch() } else { NotificationCenter.default.post(name: changed, object: nil) }
        } catch {
            showError(error)
        }
    }

    static func revealCurrentInFinder() {
        let root = OsaurusPaths.root()
        OsaurusPaths.ensureExistsSilent(root)
        NSWorkspace.shared.activateFileViewerSelecting([root])
    }

    // MARK: - Relaunch

    /// Starts a helper that reopens the app once this process has exited
    /// (giving up after 60 s), then quits through the normal teardown.
    static func relaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script =
            "i=0; while /bin/kill -0 \(pid) 2>/dev/null && [ $i -lt 300 ]; do /bin/sleep 0.2; i=$((i+1)); done; "
            + "/usr/bin/open \"$1\""
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script, "osaurus-instance-relaunch", Bundle.main.bundlePath]
        var environment = ProcessInfo.processInfo.environment
        environment[InstanceRegistry.activeInstanceEnvironmentKey] = nil
        environment[InstanceRegistry.legacyActiveInstanceEnvironmentKey] = nil
        helper.environment = environment
        do {
            try helper.run()
        } catch {
            print("[Instances] Could not start the relaunch helper: \(error)")
        }
        // A run-loop callout, not a main-queue task: see the terminate note
        // in `OnboardingService.performFactoryReset`.
        RunLoop.main.perform(inModes: [.common]) {
            CrashReportingService.shared.withAppHangTrackingPaused {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    // MARK: - Dialogs

    private static func loadForEditing() -> OsaurusInstanceRegistryDocument? {
        do {
            return try InstanceRegistry.load() ?? OsaurusInstanceRegistryDocument()
        } catch {
            showMessage(
                title: L("Instances could not be read"),
                message: L("Fix or remove \(InstanceRegistry.registryFile().path), then try again.")
            )
            return nil
        }
    }

    private static func promptForName(title: String, message: String, confirm: String, initial: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: L("Cancel"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        field.placeholderString = L("Instance name")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard run(alert) == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    private static func confirm(title: String, message: String, confirm: String, destructive: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = destructive ? .critical : .informational
        alert.messageText = title
        alert.informativeText = message
        let button = alert.addButton(withTitle: confirm)
        button.hasDestructiveAction = destructive
        alert.addButton(withTitle: L("Cancel"))
        if destructive { button.keyEquivalent = "" }
        return run(alert) == .alertFirstButtonReturn
    }

    private static func showError(_ error: Error) {
        let message: String
        switch error as? InstanceEditError {
        case .emptyName:
            message = L("Enter a name for the Instance.")
        case .duplicateName:
            message = L("Another Instance already uses that name.")
        case .defaultInstance:
            message = L("The Default Instance can't be changed this way.")
        case .unknownInstance:
            message = L("That Instance no longer exists.")
        case .inUseElsewhere(let bundleIds):
            message = L(
                "This Instance is open in another Osaurus app (\(bundleIds.joined(separator: ", "))). Switch that app to a different Instance first."
            )
        case nil:
            message = error.localizedDescription
        }
        showMessage(title: L("Couldn't update Instances"), message: message)
    }

    private static func showMessage(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: L("OK"))
        _ = run(alert)
    }

    private static func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        return CrashReportingService.shared.withAppHangTrackingPaused { alert.runModal() }
    }
}
