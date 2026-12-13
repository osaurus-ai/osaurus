//
//  TestProcessIsolation.swift
//  osaurus
//
//  Keeps test processes away from the developer's real Osaurus data and
//  login Keychain, whether or not the run set OSAURUS_TEST_ROOT and
//  OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS.
//

import Foundation

/// Thrown when a test process tries to open a store under the real
/// `~/.osaurus` (or another Instance's data).
public struct RealDataAccessRefused: Error, LocalizedError, Equatable {
    public let path: String

    public init(path: String) {
        self.path = path
    }

    public var errorDescription: String? {
        "Refused to open \(path): test processes never touch the real Osaurus data. "
            + "Set OSAURUS_TEST_ROOT, or OSAURUS_TESTS_USE_REAL_ROOT=1 to opt in."
    }
}

public enum TestProcessIsolation {
    public static let useRealRootEnvironmentKey = "OSAURUS_TESTS_USE_REAL_ROOT"
    public static let useRealKeychainEnvironmentKey = "OSAURUS_TESTS_USE_REAL_KEYCHAIN"

    /// True inside an XCTest or Swift Testing process. Fixed at launch, so it
    /// is read once: `OsaurusPaths.root()` asks on every call.
    public static let isTestProcess: Bool = {
        let env = ProcessInfo.processInfo.environment
        let name = ProcessInfo.processInfo.processName
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || name == "xctest"
            || name.hasSuffix(".xctest")
            || name == "swiftpm-testing-helper"
            || Bundle.main.bundlePath.hasSuffix(".xctest")
            || NSClassFromString("XCTestCase") != nil
    }()

    /// Whether this process must stay off the real data root.
    public static var isolatesRealRoot: Bool {
        isTestProcess && !isSet(useRealRootEnvironmentKey)
    }

    /// Whether this process must stay off the login Keychain.
    public static var disablesKeychain: Bool {
        isTestProcess && !isSet(useRealKeychainEnvironmentKey)
    }

    /// A data root of this process's own under the temporary directory, used
    /// when a test process set no root of its own.
    public static var temporaryRoot: URL { temporaryBase.appendingPathComponent("root", isDirectory: true) }

    /// The Instances directory that pairs with `temporaryRoot`.
    public static var temporaryInstancesDirectory: URL {
        temporaryBase.appendingPathComponent("instances", isDirectory: true)
    }

    private static let temporaryBase: URL = {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osaurus-tests-\(getpid())-\(UUID().uuidString.prefix(8).lowercased())",
                isDirectory: true
            )
        try? FileManager.default.createDirectory(
            at: base.appendingPathComponent("root", isDirectory: true),
            withIntermediateDirectories: true
        )
        return base
    }()

    /// `~/.osaurus` and the Instances folders, for every way the home
    /// directory can be resolved.
    public static var realDataDirectories: [URL] {
        var homes = [FileManager.default.homeDirectoryForCurrentUser.path, NSHomeDirectory()]
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            homes.append(String(cString: dir))
        }
        var seen = Set<String>()
        let real = homes.flatMap { home -> [URL] in
            let homeURL = URL(fileURLWithPath: home, isDirectory: true)
            return [".osaurus", ".osaurus-instances", ".osaurus-spaces"].map {
                homeURL.appendingPathComponent($0, isDirectory: true)
            }
        }
        return (real + additionalRealDataDirectoriesForTesting).filter { seen.insert(canonicalPath($0)).inserted }
    }

    /// Extra folders the guards treat as real data, so tests can exercise
    /// them without pointing anything at `~/.osaurus`. Never replaces the
    /// real ones.
    public static var additionalRealDataDirectoriesForTesting: [URL] {
        get { testDirectoriesLock.withLock { _additionalRealDataDirectories } }
        set { testDirectoriesLock.withLock { _additionalRealDataDirectories = newValue } }
    }

    private static let testDirectoriesLock = NSLock()
    nonisolated(unsafe) private static var _additionalRealDataDirectories: [URL] = []

    /// Whether `url` is, or is inside, the real data root or an Instance.
    public static func isRealData(_ url: URL) -> Bool {
        let path = canonicalPath(url)
        return realDataDirectories.contains { root in
            let rootPath = canonicalPath(root)
            return path == rootPath || path.hasPrefix(rootPath + "/")
        }
    }

    /// Throws when a test process is about to open `url` in the real data.
    public static func refuseRealData(_ url: URL) throws {
        guard isolatesRealRoot, isRealData(url) else { return }
        throw RealDataAccessRefused(path: url.path)
    }

    private static func isSet(_ key: String) -> Bool {
        guard let raw = getenv(key) else { return false }
        return String(cString: raw) == "1"
    }

    /// APFS is case-insensitive by default, so `~/.Osaurus` is the same folder.
    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
    }
}
