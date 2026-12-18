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

        let failures = EvalStrictIsolation.preflightFailures(
            environment: ProcessInfo.processInfo.environment,
            temporaryDirectory: EvalStrictIsolation.temporaryDirectory,
            home: home,
            isSandboxed: EvalStrictIsolation.processIsSandboxed(),
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        )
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

        return EvalIsolationProbeReport(checks: checks)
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
