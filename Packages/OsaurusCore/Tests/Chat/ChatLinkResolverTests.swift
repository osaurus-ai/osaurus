//
//  ChatLinkResolverTests.swift
//  osaurus
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct ChatLinkResolverTests {

    private struct TempFixture {
        let root: URL
        let workingFolder: URL
        let outsideDir: URL
        let sandboxHostHome: URL
        let sandboxHostShared: URL
        let sandboxOtherHome: URL
        let artifactsRoot: URL
        let sessionArtifactsDir: URL
        let otherSessionArtifactsDir: URL
        let context: ChatLinkContext

        init() throws {
            let fm = FileManager.default
            let base = fm.temporaryDirectory.appendingPathComponent("osaurus-chat-link-tests-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: base, withIntermediateDirectories: true)

            root = base
            workingFolder = base.appendingPathComponent("work", isDirectory: true)
            outsideDir = base.appendingPathComponent("outside", isDirectory: true)
            sandboxHostHome = base.appendingPathComponent("sandbox/agents/test-agent", isDirectory: true)
            sandboxHostShared = base.appendingPathComponent("sandbox/shared", isDirectory: true)
            sandboxOtherHome = base.appendingPathComponent("sandbox/agents/other-agent", isDirectory: true)
            artifactsRoot = base.appendingPathComponent("artifacts", isDirectory: true)
            sessionArtifactsDir = artifactsRoot.appendingPathComponent("session-current", isDirectory: true)
            otherSessionArtifactsDir = artifactsRoot.appendingPathComponent("session-other", isDirectory: true)

            for dir in [
                workingFolder,
                workingFolder.appendingPathComponent("sub", isDirectory: true),
                outsideDir,
                sandboxHostHome,
                sandboxHostHome.appendingPathComponent("nested", isDirectory: true),
                sandboxHostShared,
                sandboxOtherHome,
                sessionArtifactsDir,
                otherSessionArtifactsDir,
            ] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            let mount = ChatLinkContext.SandboxMount(
                guestHome: "/workspace/agents/test-agent",
                hostHome: sandboxHostHome,
                guestShared: "/workspace/shared",
                hostShared: sandboxHostShared
            )
            context = ChatLinkContext(
                workingFolder: workingFolder,
                sandboxMount: mount,
                artifactsRoot: artifactsRoot,
                sessionId: "session-current"
            )
        }

        @discardableResult
        func writeFile(_ relativePath: String, under dir: URL, content: String = "<h1>ok</h1>") throws -> URL {
            let url = dir.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(content.utf8).write(to: url)
            return url
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func markdownLinkAttribute(_ markdown: String) throws -> Any {
        let attr = try NSAttributedString(
            markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
        return try #require(attr.attribute(.link, at: 0, effectiveRange: nil))
    }

    private func sameFile(_ a: URL?, _ b: URL) -> Bool {
        guard let a else { return false }
        return a.standardizedFileURL.resolvingSymlinksInPath().path
            == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: - Step 0 URL shapes

    @Test("Resolves bare filename, relative path, absolute host path, sandbox path, and file:// URL")
    func resolvesAllStep0Shapes() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        let bareFile = try fx.writeFile("report.html", under: fx.workingFolder)
        let relFile = try fx.writeFile("sub/detail.html", under: fx.workingFolder)
        let absFile = try fx.writeFile("host-only.html", under: fx.outsideDir)
        let sandboxHomeFile = try fx.writeFile("nested/chart.html", under: fx.sandboxHostHome)
        let sandboxSharedFile = try fx.writeFile("shared.html", under: fx.sandboxHostShared)
        let artifactFile = try fx.writeFile("deliverable.html", under: fx.sessionArtifactsDir)

        // Bare filename
        let bareLink = try markdownLinkAttribute("[bare](report.html)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: bareLink, context: fx.context) {
            #expect(sameFile(resolved, bareFile))
        } else {
            Issue.record("Expected bare filename to resolve to workingFolder/report.html")
        }

        // Relative path and ./ relative path
        let relLink = try markdownLinkAttribute("[rel](sub/detail.html)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: relLink, context: fx.context) {
            #expect(sameFile(resolved, relFile))
        } else {
            Issue.record("Expected relative path to resolve to workingFolder/sub/detail.html")
        }

        let dotRelLink = try markdownLinkAttribute("[dot](./report.html)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: dotRelLink, context: fx.context) {
            #expect(sameFile(resolved, bareFile))
        } else {
            Issue.record("Expected ./report.html to resolve to workingFolder/report.html")
        }

        // Absolute host path
        let absLink = try markdownLinkAttribute("[abs](\(absFile.path))")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: absLink, context: fx.context) {
            #expect(sameFile(resolved, absFile))
        } else {
            Issue.record("Expected absolute host path to resolve")
        }

        // Sandbox paths (agent home, shared, tilde, and file:// wrapped sandbox path)
        let sbHomeLink = try markdownLinkAttribute("[sb](/workspace/agents/test-agent/nested/chart.html)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: sbHomeLink, context: fx.context) {
            #expect(sameFile(resolved, sandboxHomeFile))
        } else {
            Issue.record("Expected sandbox home path to resolve to hostHome")
        }

        let sbSharedLink = try markdownLinkAttribute("[shared](/workspace/shared/shared.html)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: sbSharedLink, context: fx.context) {
            #expect(sameFile(resolved, sandboxSharedFile))
        } else {
            Issue.record("Expected sandbox shared path to resolve to hostShared")
        }

        let sbFileURL = try markdownLinkAttribute("[sbfile](file:///workspace/agents/test-agent/nested/chart.html)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: sbFileURL, context: fx.context) {
            #expect(sameFile(resolved, sandboxHomeFile))
        } else {
            Issue.record("Expected file:///workspace/... to map through sandbox mount")
        }

        // file:// URLs (absolute, localhost, and malformed file://bare)
        let fileURLLink = try markdownLinkAttribute("[f](file://\(absFile.path))")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: fileURLLink, context: fx.context) {
            #expect(sameFile(resolved, absFile))
        } else {
            Issue.record("Expected file:// URL to resolve")
        }

        let fileLocalhostLink = try markdownLinkAttribute("[fl](file://localhost\(absFile.path))")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: fileLocalhostLink, context: fx.context) {
            #expect(sameFile(resolved, absFile))
        } else {
            Issue.record("Expected file://localhost/... URL to resolve")
        }

        let malformedFileLink = try markdownLinkAttribute("[fbare](file://report.html)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: malformedFileLink, context: fx.context) {
            #expect(sameFile(resolved, bareFile))
        } else {
            Issue.record("Expected malformed file://report.html to resolve via working folder")
        }

        // Artifacts directory fallback (step d)
        let artifactFallbackLink = try markdownLinkAttribute("[art](deliverable.html)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: artifactFallbackLink, context: fx.context) {
            #expect(sameFile(resolved, artifactFile))
        } else {
            Issue.record("Expected bare filename to fall back to artifacts dir")
        }
    }

    @Test("Resolves paths containing spaces and CJK characters across all link shapes")
    func resolvesSpacesAndCJK() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        let filename = "我的 报告 测试.html"
        let workFile = try fx.writeFile(filename, under: fx.workingFolder)
        let absFile = try fx.writeFile("最终 报告.html", under: fx.outsideDir)
        let sbFile = try fx.writeFile("沙盒 结果.html", under: fx.sandboxHostHome)

        // Angle-bracketed markdown link with raw spaces and CJK
        let angleRel = try markdownLinkAttribute("[cjk](<我的 报告 测试.html>)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: angleRel, context: fx.context) {
            #expect(sameFile(resolved, workFile))
        } else {
            Issue.record("Expected angle-bracketed CJK+space link to resolve")
        }

        // Percent-encoded markdown link
        let encodedName = try #require(filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed))
        let encodedLink = try markdownLinkAttribute("[enc](\(encodedName))")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: encodedLink, context: fx.context) {
            #expect(sameFile(resolved, workFile))
        } else {
            Issue.record("Expected percent-encoded CJK+space link to resolve")
        }

        // Raw String attribute with unencoded spaces & CJK (fails URL(string:))
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: filename, context: fx.context) {
            #expect(sameFile(resolved, workFile))
        } else {
            Issue.record("Expected raw String attribute with spaces & CJK to resolve")
        }

        // Absolute host path with spaces & CJK
        let absLink = try markdownLinkAttribute("[abs](<\(absFile.path)>)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: absLink, context: fx.context) {
            #expect(sameFile(resolved, absFile))
        } else {
            Issue.record("Expected absolute CJK+space link to resolve")
        }

        // file:// URL with spaces & CJK
        let fileLink = try markdownLinkAttribute("[file](<file://\(absFile.path)>)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: fileLink, context: fx.context) {
            #expect(sameFile(resolved, absFile))
        } else {
            Issue.record("Expected file:// CJK+space link to resolve")
        }

        // Sandbox path with spaces & CJK
        let sbLink = try markdownLinkAttribute("[sb](</workspace/agents/test-agent/沙盒 结果.html>)")
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: sbLink, context: fx.context) {
            #expect(sameFile(resolved, sbFile))
        } else {
            Issue.record("Expected sandbox CJK+space link to resolve")
        }
    }

    @Test("Respects resolution precedence: working folder > sandbox mount > artifacts dir")
    func respectsPrecedenceOrder() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        let workFile = try fx.writeFile("same.html", under: fx.workingFolder, content: "work")
        let sandboxFile = try fx.writeFile("same.html", under: fx.sandboxHostHome, content: "sandbox")
        let artifactFile = try fx.writeFile("same.html", under: fx.sessionArtifactsDir, content: "artifact")

        // All three present -> working folder wins
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: "same.html", context: fx.context) {
            #expect(sameFile(resolved, workFile))
        } else {
            Issue.record("Expected working folder to win")
        }

        // No working folder -> sandbox mount wins over artifacts
        var noWork = fx.context
        noWork.workingFolder = nil
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: "same.html", context: noWork) {
            #expect(sameFile(resolved, sandboxFile))
        } else {
            Issue.record("Expected sandbox mount to win when working folder is nil")
        }

        // Neither working folder nor sandbox mount -> artifacts dir wins
        var artifactsOnly = noWork
        artifactsOnly.sandboxMount = nil
        if case .openFile(let resolved) = ChatLinkResolver.resolve(rawLink: "same.html", context: artifactsOnly) {
            #expect(sameFile(resolved, artifactFile))
        } else {
            Issue.record("Expected artifacts dir to win when working folder and sandbox mount are nil")
        }
    }

    // MARK: - Traversal / Escape Refusal

    @Test("Refuses .. escape attempts and symlink escapes out of working folder, sandbox, and artifacts")
    func refusesParentDirectoryAndSymlinkEscapes() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        let secret = try fx.writeFile("secret.html", under: fx.outsideDir, content: "secret")
        let otherAgentSecret = try fx.writeFile("secret.html", under: fx.sandboxOtherHome, content: "other")

        // Relative .. escapes from working folder
        for attempt in [
            "../outside/secret.html",
            "sub/../../outside/secret.html",
            "%2e%2e/outside/secret.html",
            "..%2foutside/secret.html",
        ] {
            let result = ChatLinkResolver.resolve(rawLink: attempt, context: fx.context)
            guard case .fileNotFound = result else {
                Issue.record("Expected .. escape '\(attempt)' to be rejected, got \(result)")
                continue
            }
        }

        // Sandbox .. escape and other agent's home
        for attempt in [
            "/workspace/agents/test-agent/../other-agent/secret.html",
            "/workspace/agents/other-agent/secret.html",
            "/workspace/shared/../agents/other-agent/secret.html",
        ] {
            let result = ChatLinkResolver.resolve(rawLink: attempt, context: fx.context)
            guard case .fileNotFound = result else {
                Issue.record("Expected sandbox escape '\(attempt)' to be rejected, got \(result)")
                continue
            }
        }
        _ = otherAgentSecret

        // Artifact .. escape
        for attempt in [
            "artifact:../outside/secret.html",
            "artifact://../../outside/secret.html",
            "artifact:%2e%2e/outside/secret.html",
        ] {
            let result = ChatLinkResolver.resolve(rawLink: attempt, context: fx.context)
            guard case .fileNotFound = result else {
                Issue.record("Expected artifact escape '\(attempt)' to be rejected, got \(result)")
                continue
            }
        }

        // Symlink inside working folder pointing outside working folder
        let symlink = fx.workingFolder.appendingPathComponent("escape-link.html")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: secret)
        let symlinkResult = ChatLinkResolver.resolve(rawLink: "escape-link.html", context: fx.context)
        guard case .fileNotFound = symlinkResult else {
            Issue.record("Expected symlink escape to be rejected, got \(symlinkResult)")
            return
        }
    }

    // MARK: - Missing Files, Artifacts, Unknown Schemes, and Open Failures

    @Test("Missing file, missing artifact, and unknown schemes show toasts and never open")
    func missingFilesAndUnknownSchemesShowToasts() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        final class Spy: @unchecked Sendable {
            var openedURLs: [URL] = []
            var revealedURLs: [URL] = []
            var toasts: [(title: String, message: String)] = []
        }

        let spy = Spy()
        let actions = ChatLinkHandler.Actions(
            openURL: { url, _ in spy.openedURLs.append(url) },
            revealInFinder: { url in spy.revealedURLs.append(url) },
            showToast: { title, message in spy.toasts.append((title, message)) },
            knowledgeLookup: { _ in nil }
        )

        // Missing file
        let missing = ChatLinkHandler.handle(rawLink: "missing-report.html", context: fx.context, actions: actions)
        #expect(missing == .fileNotFound(displayPath: "missing-report.html"))
        #expect(spy.openedURLs.isEmpty)
        #expect(spy.toasts.last?.message == "missing-report.html")

        // Missing artifact (previously returned silently!)
        let missingArtifact = ChatLinkHandler.handle(
            rawLink: try markdownLinkAttribute("[a](artifact:gone.pdf)"),
            context: fx.context,
            actions: actions
        )
        #expect(missingArtifact == .fileNotFound(displayPath: "gone.pdf"))
        #expect(spy.openedURLs.isEmpty)
        #expect(spy.revealedURLs.isEmpty)
        #expect(spy.toasts.last?.message == "gone.pdf")

        // Existing artifact (all forms: artifact:name, artifact://name, artifact:///name)
        let artFile = try fx.writeFile("deck.pdf", under: fx.sessionArtifactsDir)
        for md in ["[a](artifact:deck.pdf)", "[b](artifact://deck.pdf)", "[c](artifact:///deck.pdf)"] {
            let link = try markdownLinkAttribute(md)
            let res = ChatLinkHandler.handle(rawLink: link, context: fx.context, actions: actions)
            if case .revealArtifact(let found) = res {
                #expect(sameFile(found, artFile))
            } else {
                Issue.record("Expected artifact link \(md) to reveal artifact, got \(res)")
            }
        }
        #expect(spy.revealedURLs.count == 3)
        #expect(spy.openedURLs.isEmpty)

        // Unknown / unsafe schemes do not open and show a toast
        for raw in ["javascript:alert(1)", "foo://bar/baz", "data:text/html,hi", "https://", "#section"] {
            let toastCountBefore = spy.toasts.count
            let res = ChatLinkHandler.handle(rawLink: raw, context: fx.context, actions: actions)
            if case .unsupportedLink = res {
                #expect(spy.toasts.count == toastCountBefore + 1)
            } else {
                Issue.record("Expected '\(raw)' to classify as unsupportedLink, got \(res)")
            }
        }
        #expect(spy.openedURLs.isEmpty)
    }

    @Test("sandbox: links resolve like file: links, on the host or in the sandbox")
    func sandboxSchemeLinksResolve() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        let artifact = try fx.writeFile("comparison_v4.html", under: fx.sessionArtifactsDir)
        let spaced = try fx.writeFile("对比 报告.html", under: fx.sessionArtifactsDir)
        let guest = try fx.writeFile("nested/chart.html", under: fx.sandboxHostHome)
        let cases: [(Any, URL)] = [
            (try markdownLinkAttribute("[a](sandbox:\(artifact.path))"), artifact),
            ("sandbox://\(artifact.path)", artifact),
            ("SANDBOX:\(artifact.path)", artifact),
            ("sandbox:comparison_v4.html", artifact),
            ("sandbox:\(spaced.path)", spaced),
            ("sandbox:/workspace/agents/test-agent/nested/chart.html", guest),
        ]
        for (link, expected) in cases {
            let res = ChatLinkResolver.resolve(rawLink: link, context: fx.context, knowledgeLookup: { _ in nil })
            guard case .openFile(let found) = res else {
                Issue.record("Expected \(link) to open a file, got \(res)")
                continue
            }
            #expect(sameFile(found, expected))
        }

        for raw in ["sandbox:/mnt/data/gone.pdf", "sandbox:../outside/secret.html"] {
            let res = ChatLinkResolver.resolve(rawLink: raw, context: fx.context, knowledgeLookup: { _ in nil })
            guard case .fileNotFound = res else {
                Issue.record("Expected \(raw) to be not found, got \(res)")
                continue
            }
        }
    }

    @Test("Mail, Calendar, Reminders and Contacts deep links open in their apps")
    func appleAppDeepLinksOpen() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        final class Spy: @unchecked Sendable {
            var openedURLs: [URL] = []
            var toasts: [(title: String, message: String)] = []
        }

        let spy = Spy()
        let actions = ChatLinkHandler.Actions(
            openURL: { url, _ in spy.openedURLs.append(url) },
            revealInFinder: { _ in },
            showToast: { title, message in spy.toasts.append((title, message)) },
            knowledgeLookup: { _ in nil }
        )

        let links = [
            "message://%3C1234@example.com%3E",
            "ical://ekevent/ABC-123",
            "x-apple-reminderkit://REMCDReminder/ABC-123",
            "addressbook://ABC-123:ABPerson",
        ]
        for raw in links {
            let res = ChatLinkHandler.handle(rawLink: raw, context: fx.context, actions: actions)
            #expect(res == .openExternal(try #require(URL(string: raw))), "\(raw) should open, got \(res)")
        }
        #expect(spy.openedURLs.map(\.absoluteString) == links)
        #expect(spy.toasts.isEmpty)
    }

    @Test("Open failure invokes onFailure: external links toast, files reveal in Finder and toast")
    func openFailureShowsToastAndRevealsFiles() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        let file = try fx.writeFile("report.html", under: fx.workingFolder)

        final class Spy: @unchecked Sendable {
            var openedURLs: [URL] = []
            var revealedURLs: [URL] = []
            var toasts: [(title: String, message: String)] = []
        }
        let spy = Spy()
        let failingActions = ChatLinkHandler.Actions(
            openURL: { url, onFailure in
                spy.openedURLs.append(url)
                onFailure()
            },
            revealInFinder: { spy.revealedURLs.append($0) },
            showToast: { spy.toasts.append(($0, $1)) },
            knowledgeLookup: { _ in nil }
        )

        // External https link fails to open -> shows toast
        _ = ChatLinkHandler.handle(rawLink: "https://example.com/docs", context: fx.context, actions: failingActions)
        #expect(spy.openedURLs.last?.absoluteString == "https://example.com/docs")
        #expect(spy.revealedURLs.isEmpty)
        #expect(spy.toasts.count == 1)
        #expect(spy.toasts.last?.message == "https://example.com/docs")

        // File link fails to open -> reveals in Finder and shows toast
        _ = ChatLinkHandler.handle(rawLink: "report.html", context: fx.context, actions: failingActions)
        #expect(sameFile(spy.openedURLs.last, file))
        #expect(sameFile(spy.revealedURLs.last, file))
        #expect(spy.toasts.count == 2)
        #expect(spy.toasts.last?.message == "report.html")
    }

    // MARK: - Invariant: NSWorkspace.open is never called with a nil-scheme URL

    @Test("No code path ever passes a nil-scheme URL to NSWorkspace.open")
    func neverCallsNSWorkspaceOpenWithNilSchemeURL() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        _ = try fx.writeFile("report.html", under: fx.workingFolder)
        _ = try fx.writeFile("sub/report.html", under: fx.workingFolder)
        let absFile = try fx.writeFile("abs.html", under: fx.outsideDir)
        _ = try fx.writeFile("sb.html", under: fx.sandboxHostHome)
        _ = try fx.writeFile("art.html", under: fx.sessionArtifactsDir)

        final class Spy: @unchecked Sendable {
            var openedURLs: [URL] = []
            var failureCount = 0
        }
        let spy = Spy()
        let actions = ChatLinkHandler.Actions(
            openURL: { url, _ in spy.openedURLs.append(url) },
            revealInFinder: { _ in },
            showToast: { _, _ in },
            knowledgeLookup: { _ in nil }
        )

        // Drive every link shape through ChatLinkHandler.handle
        let inputs: [Any] = [
            try markdownLinkAttribute("[1](report.html)"),
            try markdownLinkAttribute("[2](sub/report.html)"),
            try markdownLinkAttribute("[3](./report.html)"),
            try markdownLinkAttribute("[4](../outside/abs.html)"),
            try markdownLinkAttribute("[5](\(absFile.path))"),
            try markdownLinkAttribute("[6](/workspace/agents/test-agent/sb.html)"),
            try markdownLinkAttribute("[7](file://\(absFile.path))"),
            try markdownLinkAttribute("[8](file://report.html)"),
            try markdownLinkAttribute("[9](<我的 报告.html>)"),
            try markdownLinkAttribute("[10](art.html)"),
            try markdownLinkAttribute("[11](missing.html)"),
            try markdownLinkAttribute("[12](artifact:art.html)"),
            try markdownLinkAttribute("[13](artifact:missing.html)"),
            try markdownLinkAttribute("[14](https://example.com)"),
            try markdownLinkAttribute("[15](mailto:test@example.com)"),
            try markdownLinkAttribute("[16](javascript:alert(1))"),
            try markdownLinkAttribute("[17](foo://bar)"),
            URL(string: "bare-url.html")!,
            URL(string: "/nonexistent/path.html")!,
            "raw unencoded path 测试.html",
        ]

        for input in inputs {
            _ = ChatLinkHandler.handle(rawLink: input, context: fx.context, actions: actions)
        }

        #expect(!spy.openedURLs.isEmpty)
        for url in spy.openedURLs {
            #expect(url.scheme != nil && !url.scheme!.isEmpty, "NSWorkspace.open received nil/empty scheme URL: \(url)")
        }

        // Also test openAsync directly with nil-scheme URLs — must refuse before calling workspace
        var workspaceCalled = false
        for badURL in [
            URL(string: "report.html")!,
            URL(string: "sub/report.html")!,
            URL(string: "/tmp/report.html")!,
        ] {
            #expect(badURL.scheme == nil)
            ChatLinkHandler.openAsync(
                badURL,
                openWithWorkspace: { _, _, _ in workspaceCalled = true },
                onFailure: { spy.failureCount += 1 }
            )
        }
        #expect(!workspaceCalled, "openAsync must never invoke NSWorkspace.open for a nil-scheme URL")
        #expect(spy.failureCount == 3)
    }

    // MARK: - View hierarchy wiring

    @Test("NativeMarkdownView propagates linkContextProvider to SelectableNSTextView, CellTextView, and CodeNSTextView")
    func nativeMarkdownViewPropagatesLinkContextProvider() throws {
        let fx = try TempFixture()
        defer { fx.cleanup() }

        let theme = CustomizableTheme.light()
        let markdown = """
            See [report](report.html).

            | File | Link |
            | --- | --- |
            | HTML | [open](sub/detail.html) |

            ```swift
            let x = 1
            ```
            """

        let mv = NativeMarkdownView()
        mv.linkContextProvider = { fx.context }
        mv.configure(text: markdown, width: 520, theme: theme, cacheKey: nil, isStreaming: false)

        func allDescendants(of view: NSView) -> [NSView] {
            view.subviews + view.subviews.flatMap { allDescendants(of: $0) }
        }

        let descendants = allDescendants(of: mv)
        let selectableViews = descendants.compactMap { $0 as? SelectableNSTextView }
        let cellViews = descendants.compactMap { $0 as? CellTextView }
        let codeViews = descendants.compactMap { $0 as? CodeNSTextView }

        #expect(!selectableViews.isEmpty)
        #expect(!cellViews.isEmpty)
        #expect(!codeViews.isEmpty)

        for view in selectableViews {
            #expect(view.linkContextProvider?() == fx.context)
        }
        for view in cellViews {
            #expect(view.linkContextProvider?() == fx.context)
        }
        for view in codeViews {
            #expect(view.linkContextProvider?() == fx.context)
        }

        // Verify updating linkContextProvider after configure propagates to existing views too
        let updatedContext = ChatLinkContext(
            workingFolder: fx.outsideDir,
            sandboxMount: nil,
            artifactsRoot: fx.artifactsRoot,
            sessionId: "updated"
        )
        mv.linkContextProvider = { updatedContext }
        for view in selectableViews {
            #expect(view.linkContextProvider?() == updatedContext)
        }
        for view in cellViews {
            #expect(view.linkContextProvider?() == updatedContext)
        }
        for view in codeViews {
            #expect(view.linkContextProvider?() == updatedContext)
        }
    }

    // MARK: - System prompt guidance

    @Test("System prompt tells model to use share_artifact and not write local markdown file links")
    func systemPromptDiscouragesLocalMarkdownLinks() {
        #expect(SystemPromptTemplates.agentLoopGuidance.contains("share_artifact"))
        #expect(SystemPromptTemplates.agentLoopGuidance.contains("markdown links to local paths"))
        #expect(SystemPromptTemplates.agentLoopGuidanceCompact.contains("share_artifact"))
        #expect(SystemPromptTemplates.agentLoopGuidanceCompact.contains("local markdown links"))
        #expect(SystemPromptTemplates.folderShareArtifactLine.contains("share_artifact"))
        #expect(SystemPromptTemplates.folderShareArtifactLine.contains("markdown links to local paths"))
        #expect(SystemPromptTemplates.folderArtifactReminder.contains("markdown links to local file paths"))
    }
}
