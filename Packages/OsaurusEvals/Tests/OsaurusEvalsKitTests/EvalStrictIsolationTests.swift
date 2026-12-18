import Foundation
import Testing
@testable import OsaurusEvalsKit

@Suite
struct EvalStrictIsolationTests {
    private let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
    private let runRoot = URL(fileURLWithPath: "/private/tmp/osaurus-agent-mode.abc", isDirectory: true)
    private var markerPath: String {
        runRoot.appendingPathComponent(EvalStrictIsolation.runMarkerName).path
    }
    private var goodEnvironment: [String: String] {
        [
            "OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS": "1",
            "OSU_MODELS_DIR": "/Users/example/MLXModels",
            "OSAURUS_TEST_ROOT": runRoot.appendingPathComponent("preboot-root").path,
        ]
    }

    private func failures(
        environment: [String: String]? = nil,
        temporaryDirectory: URL? = nil,
        isSandboxed: Bool = true,
        markers: Set<String>? = nil
    ) -> [String] {
        let present = markers ?? [markerPath]
        return EvalStrictIsolation.preflightFailures(
            environment: environment ?? goodEnvironment,
            temporaryDirectory: temporaryDirectory ?? runRoot.appendingPathComponent("tmp"),
            home: home,
            isSandboxed: isSandboxed,
            fileExists: { present.contains($0) }
        )
    }

    @Test func aCompleteStrictSetupHasNoFailures() {
        #expect(failures().isEmpty)
    }

    @Test func anUnsandboxedProcessIsRefused() {
        #expect(failures(isSandboxed: false).contains { $0.contains("not running inside a macOS sandbox") })
    }

    @Test func keychainAccessMustBeDisabled() {
        var environment = goodEnvironment
        environment["OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS"] = nil
        #expect(failures(environment: environment).contains { $0.contains("OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS") })
    }

    @Test func theModelsDirectoryMustBeExplicit() {
        var environment = goodEnvironment
        environment["OSU_MODELS_DIR"] = "  "
        #expect(failures(environment: environment).contains { $0.contains("OSU_MODELS_DIR") })
    }

    @Test func aTemporaryDirectoryOutsideAWrapperRunIsRefused() {
        let found = failures(temporaryDirectory: URL(fileURLWithPath: "/private/var/folders/xy/T"), markers: [])
        #expect(found.contains { $0.contains("not inside a wrapper run directory") })
    }

    @Test func aTemporaryDirectoryInsideTheRealRootIsRefused() {
        let inside = home.appendingPathComponent(".osaurus/tmp", isDirectory: true)
        let marker = inside.appendingPathComponent(EvalStrictIsolation.runMarkerName).path
        let found = failures(temporaryDirectory: inside, markers: [marker])
        #expect(found.contains { $0.contains("inside /Users/example/.osaurus") })
    }

    @Test func aTestRootOutsideTheRunIsRefused() {
        var environment = goodEnvironment
        environment["OSAURUS_TEST_ROOT"] = "/Users/example/.osaurus"
        #expect(failures(environment: environment).contains { $0.contains("OSAURUS_TEST_ROOT") })
    }

    @Test func strictModeIsOnOnlyForTheExactValue() {
        #expect(EvalStrictIsolation.isRequested(environment: [EvalStrictIsolation.environmentKey: "1"]))
        #expect(!EvalStrictIsolation.isRequested(environment: [EvalStrictIsolation.environmentKey: "true"]))
        #expect(!EvalStrictIsolation.isRequested(environment: [:]))
    }

    @Test func aStrictRunCreatesItsRootsUnderTheWrapperTemporaryDirectory() {
        let strict = [EvalStrictIsolation.environmentKey: "1", "TMPDIR": "/private/tmp/osaurus-agent-mode.X/tmp/"]
        #expect(EvalStrictIsolation.temporaryDirectory(environment: strict).path == "/private/tmp/osaurus-agent-mode.X/tmp")
        let ordinary = ["TMPDIR": "/private/tmp/osaurus-agent-mode.X/tmp/"]
        #expect(
            EvalStrictIsolation.temporaryDirectory(environment: ordinary) == FileManager.default.temporaryDirectory)
    }

    @Test func theTestProcessItselfIsNotSandboxed() {
        #expect(!EvalStrictIsolation.processIsSandboxed())
    }
}
