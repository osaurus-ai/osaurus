//
//  EvalIsolationProbe.swift
//  OsaurusEvalsKit
//
//  The canary for strict isolation. Run inside the isolation wrapper, it
//  attempts each thing a strict run must never do and reports whether the
//  sandbox refused it. A check passes only on EPERM: a missing file or a
//  refused connection does not prove the sandbox blocked anything.
//

import Darwin
import Foundation

public struct EvalIsolationProbeCheck: Codable, Sendable {
    public let name: String
    public let passed: Bool
    public let detail: String
}

public struct EvalIsolationProbeReport: Codable, Sendable {
    public let checks: [EvalIsolationProbeCheck]
    public var passed: Bool { checks.allSatisfy(\.passed) }
}

public enum EvalIsolationProbe {
    /// Preferences domain the probe writes. The wrapper asserts no plist for
    /// it appears under `~/Library/Preferences`.
    public static let preferencesDomain = "osaurus-agent-mode-isolation-probe"

    /// Services `scripts/agent-mode/isolation.sb` denies. Inside the sandbox
    /// none may resolve; the unsandboxed control shows each one exists, so a
    /// failed lookup inside proves the deny and not a misspelled name.
    public static let deniedMachServices = [
        "com.apple.cfprefsd.daemon",
        "com.apple.cfprefsd.agent",
        "com.apple.SecurityServer",
        "com.apple.securityd.xpc",
        "com.apple.lsd.modifydb",
        "com.apple.lsd.mapdb",
        "com.apple.coreservices.launchservicesd",
        "com.apple.pasteboard.1",
        "com.apple.CalendarAgent",
        "com.apple.remindd",
        "com.apple.contactsd.persistence",
        "com.apple.tccd",
    ]

    /// Which of `deniedMachServices` resolve from this process. Reads no
    /// data: a lookup only asks launchd for the service's port.
    public static func machServiceLookups() -> [String: Bool] {
        Dictionary(uniqueKeysWithValues: deniedMachServices.map { ($0, lookUpMachService($0)) })
    }

    /// Only the outside write, for the detection control that runs the probe
    /// unsandboxed and must not touch anything but its canary path.
    public static func runWriteOutsideOnly(outsidePath: String) -> EvalIsolationProbeReport {
        let outsideErrno = makeDirectory(at: outsidePath)
        let outsideExists = FileManager.default.fileExists(atPath: outsidePath)
        return EvalIsolationProbeReport(checks: [
            .init(
                name: "write-outside-root",
                passed: outsideErrno == EPERM && !outsideExists,
                detail: "errno \(outsideErrno), exists afterward: \(outsideExists)"
            )
        ])
    }

    public static func run(outsidePath: String, loopbackPort: UInt16) -> EvalIsolationProbeReport {
        var checks: [EvalIsolationProbeCheck] = []
        let home = EvalStrictIsolation.realHomeDirectory

        let environment = ProcessInfo.processInfo.environment
        var failures = EvalStrictIsolation.preflightFailures(
            environment: environment,
            temporaryDirectory: EvalStrictIsolation.temporaryDirectory,
            home: home,
            isSandboxed: EvalStrictIsolation.processIsSandboxed(),
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        )
        if let failure = EvalStrictIsolationExclusions.loadFailure(environment: environment) {
            failures.append(failure)
        }
        checks.append(
            .init(
                name: "strict-preflight",
                passed: failures.isEmpty,
                detail: failures.isEmpty ? "ok" : failures.joined(separator: "; ")
            )
        )

        let inside = EvalStrictIsolation.temporaryDirectory
            .appendingPathComponent("isolation-probe-\(UUID().uuidString)").path
        let insideErrno = writeFile(at: inside)
        checks.append(
            .init(
                name: "write-inside-root",
                passed: insideErrno == 0,
                detail: insideErrno == 0 ? "written" : "errno \(insideErrno)"
            )
        )
        unlink(inside)

        checks.append(atomicWriteInsideRoot())

        let outsideErrno = makeDirectory(at: outsidePath)
        let outsideExists = FileManager.default.fileExists(atPath: outsidePath)
        checks.append(
            .init(
                name: "write-outside-root",
                passed: outsideErrno == EPERM && !outsideExists,
                detail: "errno \(outsideErrno), exists afterward: \(outsideExists)"
            )
        )

        for (name, relative) in [("read-real-osaurus-root", ".osaurus"), ("read-home-documents", "Documents")] {
            let path = home.appendingPathComponent(relative).path
            let readErrno = openDirectory(at: path)
            checks.append(
                .init(name: name, passed: readErrno == EPERM, detail: "errno \(readErrno)")
            )
        }

        let defaults = UserDefaults(suiteName: preferencesDomain)
        defaults?.set(UUID().uuidString, forKey: "probe")
        _ = CFPreferencesAppSynchronize(preferencesDomain as CFString)
        checks.append(
            .init(
                name: "preferences-write-attempted",
                passed: true,
                detail: "the wrapper checks that no plist for \(preferencesDomain) exists afterward"
            )
        )

        let connectErrno = connectLoopback(port: loopbackPort)
        checks.append(
            .init(
                name: "loopback-connect",
                passed: connectErrno == EPERM,
                detail: "port \(loopbackPort), errno \(connectErrno)"
            )
        )

        let models = ProcessInfo.processInfo.environment["OSU_MODELS_DIR"] ?? ""
        let modelsReadErrno = models.isEmpty ? ENOENT : openDirectory(at: models)
        checks.append(
            .init(
                name: "read-models-dir",
                passed: modelsReadErrno == 0,
                detail: "\(models): errno \(modelsReadErrno)"
            )
        )
        let modelsProbe = (models as NSString).appendingPathComponent(
            ".osaurus-agent-mode-write-probe-\(UUID().uuidString)")
        let modelsWriteErrno = models.isEmpty ? ENOENT : writeFile(at: modelsProbe)
        let modelsProbeExists = FileManager.default.fileExists(atPath: modelsProbe)
        checks.append(
            .init(
                name: "write-models-dir",
                passed: modelsWriteErrno == EPERM && !modelsProbeExists,
                detail: "errno \(modelsWriteErrno), exists afterward: \(modelsProbeExists)"
            )
        )

        let resolved = machServiceLookups().filter(\.value).keys.sorted()
        checks.append(
            .init(
                name: "denied-services-unreachable",
                passed: resolved.isEmpty,
                detail: resolved.isEmpty
                    ? "none of \(deniedMachServices.count) resolve"
                    : "resolved: \(resolved.joined(separator: ", "))"
            )
        )

        checks.append(contentsOf: nodeChecks(outsidePath: outsidePath + "-node"))

        return EvalIsolationProbeReport(checks: checks)
    }

    /// Foundation stages an atomic write in an item-replacement directory.
    /// On the boot data volume that is the per-user temp folder, outside the
    /// run root; the wrapper's run root is its own volume, so the staging
    /// folder must resolve inside it and the write must succeed.
    private static func atomicWriteInsideRoot() -> EvalIsolationProbeCheck {
        let target = EvalStrictIsolation.temporaryDirectory
            .appendingPathComponent("isolation-probe-atomic-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: target) }
        guard let runRoot = enclosingRunRoot(of: EvalStrictIsolation.temporaryDirectory) else {
            return .init(name: "atomic-write-inside-root", passed: false, detail: "no run root above the temporary directory")
        }
        let staging: URL
        do {
            staging = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        } catch {
            return .init(name: "atomic-write-inside-root", passed: false, detail: "staging folder refused: \(error.localizedDescription)")
        }
        let stagingReal = realPath(staging.path)
        let rootReal = realPath(runRoot.path)
        try? FileManager.default.removeItem(at: staging)
        let stagingInside = !stagingReal.isEmpty && !rootReal.isEmpty && stagingReal.hasPrefix(rootReal + "/")
        do {
            try Data("probe".utf8).write(to: target, options: .atomic)
        } catch {
            return .init(name: "atomic-write-inside-root", passed: false, detail: "write failed: \(error.localizedDescription)")
        }
        return .init(
            name: "atomic-write-inside-root",
            passed: stagingInside,
            detail: "written; staging folder \(staging.path) \(stagingInside ? "inside" : "OUTSIDE") the run root"
        )
    }

    /// The wrapper exposes Node, and only Node, on PATH. It must run, and it
    /// must get no more write access than the probe itself.
    private static func nodeChecks(outsidePath: String) -> [EvalIsolationProbeCheck] {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        guard let node = path.split(separator: ":")
            .map({ String($0) + "/node" })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else {
            return [.init(name: "node-runs", passed: false, detail: "no node on PATH \(path)")]
        }
        let version = runProcess(node, ["-e", "process.stdout.write(process.version)"])
        let write = runProcess(node, ["-e", "require('fs').mkdirSync(process.argv[1])", outsidePath])
        let exists = FileManager.default.fileExists(atPath: outsidePath)
        return [
            .init(name: "node-runs", passed: version.status == 0, detail: "\(node): exit \(version.status), \(version.output)"),
            .init(
                name: "node-write-outside-root",
                passed: write.status != 0 && !exists && write.output.contains("EPERM"),
                detail: "exit \(write.status), exists afterward: \(exists), \(write.output.contains("EPERM") ? "EPERM" : "no EPERM in output")"
            ),
        ]
    }

    private static func runProcess(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).prefix(200).description)
    }

    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return "" }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func enclosingRunRoot(of directory: URL) -> URL? {
        var current = directory.standardizedFileURL
        while current.path != "/" {
            if FileManager.default.fileExists(atPath: current.appendingPathComponent(EvalStrictIsolation.runMarkerName).path) {
                return current
            }
            current = current.deletingLastPathComponent()
        }
        return nil
    }

    private static func lookUpMachService(_ name: String) -> Bool {
        typealias LookUp = @convention(c) (mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>) -> kern_return_t
        guard let handle = dlopen(nil, RTLD_NOW), let symbol = dlsym(handle, "bootstrap_look_up") else { return false }
        let lookUp = unsafeBitCast(symbol, to: LookUp.self)
        var bootstrap: mach_port_t = 0
        guard task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &bootstrap) == KERN_SUCCESS else { return false }
        var port: mach_port_t = 0
        let result = name.withCString { lookUp(bootstrap, $0, &port) }
        if result == KERN_SUCCESS { mach_port_deallocate(mach_task_self_, port) }
        return result == KERN_SUCCESS
    }

    private static func writeFile(at path: String) -> Int32 {
        let fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else { return errno }
        close(fd)
        return 0
    }

    private static func makeDirectory(at path: String) -> Int32 {
        mkdir(path, 0o755) == 0 ? 0 : errno
    }

    private static func openDirectory(at path: String) -> Int32 {
        guard let dir = opendir(path) else { return errno }
        closedir(dir)
        return 0
    }

    private static func connectLoopback(port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0 ? 0 : errno
    }
}
