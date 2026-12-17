//
//  KnowledgeIgnoreRulesTests.swift
//  osaurusTests
//
//  Gitignore-style ignore matching: built-in junk defaults + parsing.
//

import Foundation
import Testing

@testable import OsaurusCore

struct KnowledgeIgnoreRulesTests {

    // MARK: - Built-in defaults (junk only, code preserved)

    @Test func defaultsIgnoreLockfilesAndMinifiedAndMaps() {
        let d = KnowledgeIgnoreRules.defaults
        #expect(d.isIgnored("bun.lock"))
        #expect(d.isIgnored("package-lock.json"))
        #expect(d.isIgnored("deep/nested/yarn.lock"))
        #expect(d.isIgnored("app.min.js"))
        #expect(d.isIgnored("styles/app.min.css"))
        #expect(d.isIgnored("dist/bundle.js.map"))
    }

    @Test func defaultsIgnoreMediaAndArchives() {
        let d = KnowledgeIgnoreRules.defaults
        #expect(d.isIgnored("assets/logo.png"))
        #expect(d.isIgnored("docs/diagram.svg"))
        #expect(d.isIgnored("release.tar.gz"))
        #expect(d.isIgnored("core.wasm"))
    }

    @Test func defaultsKeepDocsAndSourceCode() {
        let d = KnowledgeIgnoreRules.defaults
        #expect(!d.isIgnored("docs/ENGINES.md"))
        #expect(!d.isIgnored("README.md"))
        #expect(!d.isIgnored("src/core/config.ts"))
        #expect(!d.isIgnored("test/config-env.test.ts"))
    }

    // MARK: - Parsing semantics

    @Test func nameOnlyRuleMatchesAtAnyDepthAndDirContents() {
        let r = KnowledgeIgnoreRules.parse("build")
        #expect(r.isIgnored("build"))
        #expect(r.isIgnored("build/output.txt"))
        #expect(r.isIgnored("packages/x/build/output.txt"))
        #expect(!r.isIgnored("rebuild.md"))
    }

    @Test func leadingSlashAnchorsToRoot() {
        let r = KnowledgeIgnoreRules.parse("/build")
        #expect(r.isIgnored("build/out.js"))
        #expect(!r.isIgnored("packages/x/build/out.js"))
    }

    @Test func trailingSlashMatchesDirectoryContentsOnly() {
        let r = KnowledgeIgnoreRules.parse("generated/")
        #expect(r.isIgnored("generated/api.md"))
        #expect(r.isIgnored("docs/generated/api.md"))
    }

    @Test func negationReincludes() {
        let r = KnowledgeIgnoreRules.parse(
            """
            *.md
            !KEEP.md
            """
        )
        #expect(r.isIgnored("notes.md"))
        #expect(!r.isIgnored("KEEP.md"))
    }

    @Test func commentsAndBlankLinesIgnored() {
        let r = KnowledgeIgnoreRules.parse(
            """
            # a comment

            *.tmp
            """
        )
        #expect(r.isIgnored("scratch.tmp"))
        #expect(!r.isIgnored("scratch.md"))
    }

    @Test func emptyRulesIgnoreNothing() {
        let r = KnowledgeIgnoreRules.parse("")
        #expect(r.isEmpty)
        #expect(!r.isIgnored("anything.ts"))
    }

    // MARK: - Directory-aware matching (file history scans)

    @Test func directoryOnlyRuleSkipsAFileOfTheSameName() {
        let r = KnowledgeIgnoreRules.parse("build/")
        #expect(r.isIgnored("build", isDirectory: true))
        #expect(r.isIgnored("src/build", isDirectory: true))
        #expect(!r.isIgnored("build", isDirectory: false))
        #expect(!r.isIgnored("docs/build"))
    }

    @Test func slashInsideAPatternAnchorsIt() {
        let r = KnowledgeIgnoreRules.parse("docs/out\ndocs/*.md")
        #expect(r.isIgnored("docs/out/a.txt"))
        #expect(!r.isIgnored("src/docs/out/a.txt"))
        #expect(r.isIgnored("docs/a.md"))
        #expect(!r.isIgnored("docs/sub/a.md"))
    }

    @Test func entryDecisionReportsTheLastMatchingRule() {
        let r = KnowledgeIgnoreRules.parse("*.log\n!keep.log\nbuild/")
        #expect(r.entryDecision("a.log", isDirectory: false) == true)
        #expect(r.entryDecision("keep.log", isDirectory: false) == false)
        #expect(r.entryDecision("a.txt", isDirectory: false) == nil)
        #expect(r.entryDecision("build", isDirectory: true) == true)
        #expect(r.entryDecision("build", isDirectory: false) == nil)
    }

    /// Literal, `*.ext`, and `prefix*` rules take a fast path; they must
    /// agree with the general glob matcher.
    @Test func fastPathsAgreeWithTheGlobMatcher() {
        let paths = [
            "a.log", "deep/b.log", "a.log.txt", "tmpfile", "x/tmp", "x/tmp2", "node_modules",
            "a/node_modules/b", "logs", "x.LOG",
        ]
        for pattern in ["*.log", "tmp*", "node_modules", "logs"] {
            let fast = KnowledgeIgnoreRules.parse(pattern)
            for path in paths {
                let viaGlob = path.split(separator: "/").contains {
                    KnowledgeGlob.matchesPattern(String($0), pattern: pattern)
                }
                #expect(fast.isIgnored(path) == viaGlob, "\(pattern) vs \(path)")
            }
        }
    }
}
