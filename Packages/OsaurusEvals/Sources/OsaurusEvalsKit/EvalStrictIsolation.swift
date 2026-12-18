//
//  EvalStrictIsolation.swift
//  OsaurusEvalsKit
//
//  Strict isolation for agent-mode evals. A strict run executes inside a
//  macOS sandbox started by `scripts/agent-mode/run-isolated.sh`, against a
//  throwaway root that is never seeded from the user's real `~/.osaurus`.
//  The default bootstrap copies real config files and symlinks real
//  directories into its root; a strict run does neither.
//

import Darwin
import Foundation

public enum EvalStrictIsolation {
    /// Set to `1` by the isolation wrapper. Turns on strict bootstrap.
    public static let environmentKey = "OSAURUS_EVALS_STRICT_ISOLATION"

    /// File the wrapper writes at the top of its run directory. A strict run
    /// refuses to start unless its temporary directory sits under it.
    public static let runMarkerName = ".osaurus-agent-mode-run"

    /// Exit status for a refused strict start.
    public static let refusedExitCode: Int32 = 3

    public static var isRequested: Bool {
        isRequested(environment: ProcessInfo.processInfo.environment)
    }

    static func isRequested(environment: [String: String]) -> Bool {
        environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    /// Where eval roots are created. A strict run uses the wrapper's
    /// `$TMPDIR` explicitly: under `sandbox-exec`,
    /// `FileManager.temporaryDirectory` ignores `TMPDIR` and returns the
    /// per-user Darwin temp folder, which the profile does not let the run
    /// write. Without `TMPDIR` the Foundation value is returned and the
    /// preflight refuses the run.
    public static var temporaryDirectory: URL {
        temporaryDirectory(environment: ProcessInfo.processInfo.environment)
    }

    static func temporaryDirectory(environment: [String: String]) -> URL {
        if isRequested(environment: environment),
            let tmp = environment["TMPDIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !tmp.isEmpty
        {
            return URL(fileURLWithPath: tmp, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
    }

    /// The real home directory from the password database, not `$HOME`,
    /// so a caller cannot redirect the check by exporting another `HOME`.
    public static var realHomeDirectory: URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Directories a strict run must never resolve as its root.
    public static func forbiddenRoots(home: URL) -> [URL] {
        [
            home.appendingPathComponent(".osaurus", isDirectory: true),
            home.appendingPathComponent(".osaurus-instances", isDirectory: true),
            home.appendingPathComponent(".osaurus-spaces", isDirectory: true),
        ]
    }

    /// Every reason a strict run must not start. Empty means the run may
    /// proceed. Pure so the refusal paths are unit-testable.
    public static func preflightFailures(
        environment: [String: String],
        temporaryDirectory: URL,
        home: URL,
        isSandboxed: Bool,
        fileExists: (String) -> Bool
    ) -> [String] {
        var failures: [String] = []
        if !isSandboxed {
            failures.append("process is not running inside a macOS sandbox; start it through scripts/agent-mode/run-isolated.sh")
        }
        if environment["OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS"] != "1" {
            failures.append("OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS is not 1")
        }
        let models = environment["OSU_MODELS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if models.isEmpty {
            failures.append("OSU_MODELS_DIR is not set; a strict run never resolves the models store from user settings")
        }
        let tmp = temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        if runRoot(containing: tmp, fileExists: fileExists) == nil {
            failures.append("temporary directory \(tmp.path) is not inside a wrapper run directory (no \(runMarkerName) marker)")
        }
        for forbidden in forbiddenRoots(home: home) {
            let forbiddenPath = forbidden.standardizedFileURL.path
            if tmp.path == forbiddenPath || tmp.path.hasPrefix(forbiddenPath + "/") {
                failures.append("temporary directory is inside \(forbiddenPath)")
            }
        }
        if let testRoot = environment["OSAURUS_TEST_ROOT"], !testRoot.isEmpty {
            let resolved = URL(fileURLWithPath: testRoot).standardizedFileURL.resolvingSymlinksInPath()
            if runRoot(containing: resolved, fileExists: fileExists) == nil {
                failures.append("OSAURUS_TEST_ROOT \(resolved.path) is not inside the wrapper run directory")
            }
        }
        return failures
    }

    /// The nearest ancestor of `url` (inclusive) carrying the run marker.
    public static func runRoot(containing url: URL, fileExists: (String) -> Bool) -> URL? {
        var current = url.standardizedFileURL
        while current.path != "/" {
            if fileExists(current.appendingPathComponent(runMarkerName).path) {
                return current
            }
            current = current.deletingLastPathComponent()
        }
        return nil
    }

    /// Whether this process runs under a sandbox profile, via
    /// `sandbox_check(getpid(), NULL, SANDBOX_FILTER_NONE)`.
    public static func processIsSandboxed() -> Bool {
        typealias SandboxCheck = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
        guard let handle = dlopen(nil, RTLD_NOW),
            let symbol = dlsym(handle, "sandbox_check")
        else { return false }
        let check = unsafeBitCast(symbol, to: SandboxCheck.self)
        return check(getpid(), nil, 0) != 0
    }

    /// Refuse to continue a strict run whose isolation does not hold.
    public static func enforceOrExit() {
        let environment = ProcessInfo.processInfo.environment
        var failures = preflightFailures(
            environment: environment,
            temporaryDirectory: temporaryDirectory,
            home: realHomeDirectory,
            isSandboxed: processIsSandboxed(),
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        )
        if let failure = EvalStrictIsolationExclusions.loadFailure(environment: environment) {
            failures.append(failure)
        }
        guard !failures.isEmpty else { return }
        var message = "[evals] strict isolation refused to start:\n"
        for failure in failures { message += "  - \(failure)\n" }
        FileHandle.standardError.write(Data(message.utf8))
        exit(refusedExitCode)
    }
}
